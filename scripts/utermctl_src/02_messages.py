# 简体中文原文 → (en, zh-Hant, ja, ko)。键必须与 `_()` 里的原文一字不差。
TRANSLATIONS = {
    "macOS 用户名过长，uTerm 的 socket 路径连备用的短路径都超过系统上限 {limit} 字节（{path}），命令行接口无法启动。": (
        "macOS user name is too long: even uTerm's fallback socket path exceeds the system limit of {limit} bytes ({path}), so the command-line interface can't start.",
        "macOS 使用者名稱過長，uTerm 的 socket 路徑連備用的短路徑都超過系統上限 {limit} 位元組（{path}），命令列介面無法啟動。",
        "macOS のユーザ名が長すぎます。uTerm の socket パスは予備の短いパスでもシステム上限の {limit} バイトを超えるため（{path}）、コマンドラインインターフェイスを起動できません。",
        "macOS 사용자 이름이 너무 깁니다. uTerm의 socket 경로가 예비용 짧은 경로조차 시스템 한도 {limit}바이트를 넘어서({path}) 명령줄 인터페이스를 시작할 수 없습니다."),
    "macOS 用户名过长，uTerm 默认的 socket 路径（{bytes} 字节）超过系统上限 {limit} 字节：{path}。uTerm 2.1.6 及更早的版本在这样的账户上无法启动命令行接口，请把 uTerm 更新到最新版本（新版本会自动改用更短的路径）。": (
        "macOS user name is too long: uTerm's default socket path ({bytes} bytes) exceeds the system limit of {limit} bytes: {path}. uTerm 2.1.6 and earlier can't start the command-line interface on such accounts. Update uTerm to the latest version (it switches to a shorter path automatically).",
        "macOS 使用者名稱過長，uTerm 預設的 socket 路徑（{bytes} 位元組）超過系統上限 {limit} 位元組：{path}。uTerm 2.1.6 及更早的版本在這種帳號上無法啟動命令列介面，請把 uTerm 更新到最新版本（新版本會自動改用較短的路徑）。",
        "macOS のユーザ名が長すぎます。uTerm の既定の socket パス（{bytes} バイト）がシステム上限の {limit} バイトを超えています：{path}。uTerm 2.1.6 以前はこのようなアカウントでコマンドラインインターフェイスを起動できません。uTerm を最新バージョンにアップデートしてください（新しいバージョンは自動的に短いパスを使います）。",
        "macOS 사용자 이름이 너무 깁니다. uTerm의 기본 socket 경로({bytes}바이트)가 시스템 한도 {limit}바이트를 넘습니다: {path}. uTerm 2.1.6 이하 버전은 이런 계정에서 명령줄 인터페이스를 시작할 수 없으니 uTerm을 최신 버전으로 업데이트하세요(새 버전은 자동으로 더 짧은 경로를 사용합니다)."),
    "已请求后台启动 uTerm，但接口在 10 秒内没有就绪。若 uTerm 本来就在运行，确认设置 ▸ 命令行与技能 里已打开「启用命令行接口」。": (
        "Asked uTerm to start in the background, but its interface wasn't ready within 10 seconds. If uTerm is already running, make sure “Enable Command-Line Interface” is on in Settings ▸ Command Line & Skills.",
        "已要求在背景啟動 uTerm，但介面在 10 秒內沒有就緒。若 uTerm 本來就在執行，請確認「設定 ▸ 命令列與技能」裡已開啟「啟用命令列介面」。",
        "uTerm のバックグラウンド起動を要求しましたが、10 秒以内にインターフェイスの準備ができませんでした。uTerm がすでに起動している場合は、「設定 ▸ コマンドラインとスキル」で「コマンドラインインターフェイスを有効にする」がオンになっているか確認してください。",
        "uTerm을 백그라운드에서 시작하도록 요청했지만 10초 안에 인터페이스가 준비되지 않았습니다. uTerm이 이미 실행 중이라면 설정 ▸ 명령줄 및 스킬에서 '명령줄 인터페이스 활성화'가 켜져 있는지 확인하세요."),
    "uTerm 正在运行，但命令行接口没有就绪。确认 uTerm 设置 ▸ 命令行与技能 里已打开「启用命令行接口」。": (
        "uTerm is already running, but its command-line interface isn't ready. Make sure “Enable Command-Line Interface” is on in uTerm Settings ▸ Command Line & Skills.",
        "uTerm 正在執行，但命令列介面尚未就緒。請確認 uTerm「設定 ▸ 命令列與技能」裡已開啟「啟用命令列介面」。",
        "uTerm はすでに起動していますが、コマンドラインインターフェイスの準備ができていません。uTerm の「設定 ▸ コマンドラインとスキル」で「コマンドラインインターフェイスを有効にする」がオンになっているか確認してください。",
        "uTerm이 이미 실행 중이지만 명령줄 인터페이스가 준비되지 않았습니다. uTerm 설정 ▸ 명령줄 및 스킬에서 '명령줄 인터페이스 활성화'가 켜져 있는지 확인하세요."),
    "当前进程无权访问 uTerm 的 IPC socket（{paths}）。在系统设置 ▸ 隐私与安全性 里允许当前终端或应用访问其他 App 的数据，或检查沙盒权限。": (
        "This process doesn't have permission to access uTerm's IPC socket ({paths}). Allow this terminal or app to access data from other apps in System Settings ▸ Privacy & Security, or check its sandbox permissions.",
        "目前行程無權存取 uTerm 的 IPC socket（{paths}）。請在「系統設定 ▸ 隱私權與安全性」中允許目前終端機或 App 存取其他 App 的資料，或檢查沙盒權限。",
        "このプロセスには uTerm の IPC socket（{paths}）にアクセスする権限がありません。「システム設定 ▸ プライバシーとセキュリティ」でこのターミナルまたはアプリに他のアプリのデータへのアクセスを許可するか、サンドボックス権限を確認してください。",
        "현재 프로세스에 uTerm의 IPC socket({paths})에 접근할 권한이 없습니다. 시스템 설정 ▸ 개인정보 보호 및 보안에서 이 터미널 또는 앱이 다른 앱의 데이터에 접근하도록 허용하거나 샌드박스 권한을 확인하세요."),
    "uTerm 未运行，且设置中没有允许 CLI 按需启动。用户在 uTerm 设置 ▸ 命令行与技能 里打开「允许 CLI 按需启动」之后，utermctl 会自己在后台把它起起来。": (
        "uTerm isn't running, and its settings don't allow the CLI to launch it on demand. Once the user turns on “Allow CLI to Launch on Demand” in uTerm Settings ▸ Command Line & Skills, utermctl starts it in the background by itself.",
        "uTerm 未在執行，且設定中沒有允許 CLI 依需求啟動。使用者在 uTerm「設定 ▸ 命令列與技能」裡開啟「允許 CLI 依需求啟動」之後，utermctl 會自行在背景把它啟動。",
        "uTerm は起動しておらず、設定で CLI からのオンデマンド起動も許可されていません。ユーザが uTerm の「設定 ▸ コマンドラインとスキル」で「CLI からのオンデマンド起動を許可」をオンにすると、utermctl が自動的にバックグラウンドで起動します。",
        "uTerm이 실행 중이 아니며 설정에서 CLI 요청 시 실행이 허용되어 있지 않습니다. 사용자가 uTerm 설정 ▸ 명령줄 및 스킬에서 'CLI가 필요할 때 실행하도록 허용'을 켜면 utermctl이 백그라운드에서 직접 실행합니다."),
    "uTerm 命令行接口未启用；按需启动设置不会绕过接口门禁。": (
        "uTerm's command-line interface is disabled; the on-demand launch setting doesn't bypass that gate.",
        "uTerm 命令列介面未啟用；依需求啟動的設定不會繞過介面的門檻。",
        "uTerm のコマンドラインインターフェイスが無効です。オンデマンド起動の設定ではこの制限を回避できません。",
        "uTerm 명령줄 인터페이스가 꺼져 있습니다. 요청 시 실행 설정으로는 이 제한을 우회할 수 없습니다."),
    "无法唤起 uTerm 后台实例：{error}": (
        "Couldn't start a background uTerm instance: {error}",
        "無法喚起 uTerm 背景實例：{error}",
        "uTerm のバックグラウンドインスタンスを起動できません：{error}",
        "uTerm 백그라운드 인스턴스를 시작할 수 없습니다: {error}"),
    "uTerm 拒绝了按需启动：需要在 uTerm 设置 ▸ 命令行与技能 里同时打开「允许 CLI 按需启动」和「启用命令行接口」。": (
        "uTerm refused the on-demand launch: turn on both “Allow CLI to Launch on Demand” and “Enable Command-Line Interface” in uTerm Settings ▸ Command Line & Skills.",
        "uTerm 拒絕了依需求啟動：需要在 uTerm「設定 ▸ 命令列與技能」裡同時開啟「允許 CLI 依需求啟動」和「啟用命令列介面」。",
        "uTerm がオンデマンド起動を拒否しました。uTerm の「設定 ▸ コマンドラインとスキル」で「CLI からのオンデマンド起動を許可」と「コマンドラインインターフェイスを有効にする」の両方をオンにしてください。",
        "uTerm이 요청 시 실행을 거부했습니다. uTerm 설정 ▸ 명령줄 및 스킬에서 'CLI가 필요할 때 실행하도록 허용'과 '명령줄 인터페이스 활성화'를 모두 켜세요."),
    "通过正在运行的 uTerm 使用其已保存的主机执行命令、读写文件、启停转发": (
        "Use the hosts saved in a running uTerm to run commands, read and write files, and start or stop forwards",
        "透過正在執行的 uTerm 使用其已儲存的主機執行指令、讀寫檔案、啟停轉送",
        "起動中の uTerm に保存されたホストでコマンドの実行、ファイルの読み書き、転送の開始・停止を行います",
        "실행 중인 uTerm에 저장된 호스트로 명령 실행, 파일 읽기·쓰기, 포워딩 시작·중지"),
    "双机工作区热镜像、路径规范化与 Agent Worktree 沙箱池": (
        "Dual-Mac workspace hot mirroring, canonical path setup, and Agent Worktree pool",
        "雙機工作區熱鏡像、路徑規範化與 Agent Worktree 沙盒池",
        "2 台の Mac 間のワークスペース同期、正規化パス、Agent Worktree プール",
        "듀얼 Mac 워크스페이스 핫 미러링, 경로 정규화 및 Agent Worktree 풀"),
    "雷电在位感知的算力卸载（在线走远端 Mac + 共享 CAS 缓存，拔线自动本机执行）": (
        "Thunderbolt-aware compute offload (runs on remote Mac with shared CAS cache when linked, falls back locally when unplugged)",
        "雷電在位感知的算力卸載（在線走遠端 Mac + 共享 CAS 快取，拔線自動本機執行）",
        "Thunderbolt 接続検知型のビルドオフロード（接続時はリモート Mac + 共有 CAS、切断時はローカル実行）",
        "Thunderbolt 연결 감지형 연산 오프로드(연결 시 원격 Mac + 공유 CAS 캐시, 분리 시 로컬 실행)"),
    "双机按历史耗时权重并联分片运行 XCTest 测试套件": (
        "Run XCTest suites in parallel shards across local and remote Macs weighted by historical duration",
        "雙機按歷史耗時權重並聯分片執行 XCTest 測試套件",
        "履歴時間に基づく重み付けでローカルとリモート Mac に XCTest を並列シャーディング実行します",
        "이전 실행 시간 가중치에 따라 로컬 및 원격 Mac에서 XCTest를 병렬 샤딩 실행합니다"),
    "新建一台主机（不收密码与私钥：密码在 uTerm 里填，私钥引用密钥管理里已有的）": (
        "Create a host (no passwords or private keys here: enter the password in uTerm, or reference a key already in Key Manager)",
        "新增一台主機（不收密碼與私密金鑰：密碼在 uTerm 裡填，私密金鑰引用金鑰管理裡已有的）",
        "ホストを新規作成します（パスワードや秘密鍵は受け付けません。パスワードは uTerm で入力し、秘密鍵は鍵の管理にある既存の鍵を指定します）",
        "호스트를 새로 만듭니다(암호와 개인 키는 받지 않습니다. 암호는 uTerm에서 입력하고, 개인 키는 키 관리에 있는 기존 키를 지정하세요)"),
    "主机名（不能与已有主机重名）": (
        "Host name (must not match an existing host)",
        "主機名稱（不能與已有主機重名）",
        "ホスト名（既存のホストと同じ名前は使えません）",
        "호스트 이름(기존 호스트와 같은 이름은 쓸 수 없음)"),
    "地址：域名或 IP": (
        "Address: domain name or IP",
        "位址：網域名稱或 IP",
        "アドレス：ドメイン名または IP",
        "주소: 도메인 이름 또는 IP"),
    "端口，默认 22": (
        "Port, 22 by default",
        "連接埠，預設 22",
        "ポート（既定は 22）",
        "포트, 기본값 22"),
    "登录用户名": (
        "Login user name",
        "登入使用者名稱",
        "ログインユーザ名",
        "로그인 사용자 이름"),
    "认证方式；缺省时给了 --key 就是 privateKey，否则 password": (
        "Authentication method; by default privateKey when --key is given, otherwise password",
        "認證方式；預設時給了 --key 就是 privateKey，否則 password",
        "認証方式。省略時は --key を指定すれば privateKey、それ以外は password",
        "인증 방식. 생략하면 --key를 주었을 때 privateKey, 아니면 password"),
    "密钥管理里的密钥：名字、UUID 或 SHA256: 指纹（`utermctl keys` 列出）": (
        "A key in Key Manager: name, UUID, or SHA256: fingerprint (`utermctl keys` lists them)",
        "金鑰管理裡的金鑰：名稱、UUID 或 SHA256: 指紋（`utermctl keys` 列出）",
        "鍵の管理にある鍵：名前、UUID または SHA256: フィンガープリント（`utermctl keys` で一覧）",
        "키 관리에 있는 키: 이름, UUID 또는 SHA256: 지문(`utermctl keys`로 목록 확인)"),
    "分组名": (
        "Group name",
        "群組名稱",
        "グループ名",
        "그룹 이름"),
    "跳板机：已保存主机的名字或 UUID": (
        "Jump host: name or UUID of a saved host",
        "跳板主機：已儲存主機的名稱或 UUID",
        "踏み台ホスト：保存済みホストの名前または UUID",
        "점프 호스트: 저장된 호스트의 이름 또는 UUID"),
    "仅 SFTP：只传文件，不开终端、不执行命令": (
        "SFTP only: transfer files only, no terminal and no commands",
        "僅 SFTP：只傳檔案，不開終端機、不執行指令",
        "SFTP のみ：ファイル転送だけで、ターミナルもコマンド実行も使いません",
        "SFTP 전용: 파일 전송만 하고 터미널과 명령 실행은 쓰지 않음"),
    "列出密钥管理里的密钥（不含私钥）": (
        "List the keys in Key Manager (no private keys)",
        "列出金鑰管理裡的金鑰（不含私密金鑰）",
        "鍵の管理にある鍵を一覧表示（秘密鍵は含みません）",
        "키 관리에 있는 키 목록(개인 키 제외)"),
    "主机名或 UUID": (
        "Host name or UUID",
        "主機名稱或 UUID",
        "ホスト名または UUID",
        "호스트 이름 또는 UUID"),
    "主机名或 UUID，可重复": (
        "Host name or UUID; repeatable",
        "主機名稱或 UUID，可重複",
        "ホスト名または UUID（複数指定可）",
        "호스트 이름 또는 UUID, 여러 번 지정 가능"),
    "探活并报告版本与两个开关的状态": (
        "Check that uTerm is alive and report its version and both switches",
        "檢查 uTerm 是否存活，並回報版本與兩個開關的狀態",
        "uTerm の死活を確認し、バージョンと 2 つのスイッチの状態を表示",
        "uTerm 동작 여부 확인 및 버전과 두 스위치 상태 표시"),
    "列出已保存的主机，以及 Provider 列出的目标（同样用 -H 指定）": (
        "List saved hosts and the targets listed by Providers (both are picked with -H)",
        "列出已儲存的主機，以及 Provider 列出的目標（同樣用 -H 指定）",
        "保存済みのホストと Provider が一覧に出すターゲットを表示（どちらも -H で指定）",
        "저장된 호스트와 Provider가 나열한 대상 목록 표시(둘 다 -H로 지정)"),
    "查一台主机在信任库里的记录": (
        "Show a host's entry in the trust store",
        "查詢一台主機在信任庫裡的記錄",
        "ホストの信頼ストア上の記録を表示",
        "신뢰 저장소에 있는 호스트 기록 조회"),
    "按指纹钉住一台主机的密钥": (
        "Pin a host's key by fingerprint",
        "依指紋釘住一台主機的金鑰",
        "フィンガープリントでホストの鍵を固定",
        "지문으로 호스트 키 고정"),
    "必须与当前挑战一致的 SHA256:… 指纹": (
        "SHA256:… fingerprint; must match the current challenge",
        "必須與目前挑戰一致的 SHA256:… 指紋",
        "現在のチャレンジと一致する SHA256:… フィンガープリント",
        "현재 챌린지와 일치해야 하는 SHA256:… 지문"),
    "整串 shell 命令（与 -- 之后的 argv 二选一）": (
        "Whole shell command (or give argv after --, not both)",
        "整串 shell 指令（與 -- 之後的 argv 二選一）",
        "シェルコマンド全体（-- 以降の argv とどちらか一方）",
        "셸 명령 전체(-- 뒤의 argv와 둘 중 하나)"),
    "静默超时（秒）：连续这么久没有任何输出就终止命令；默认 60，封顶 1800": (
        "Idle timeout in seconds: stop the command after this long with no output; default 60, max 1800",
        "靜默逾時（秒）：連續這麼久沒有任何輸出就終止指令；預設 60，上限 1800",
        "無出力タイムアウト（秒）：この時間出力がなければコマンドを終了。既定 60、上限 1800",
        "무출력 제한 시간(초): 이 시간 동안 출력이 없으면 명령 종료. 기본 60, 최대 1800"),
    "总时长上限（秒）：不管有没有输出，跑满就终止；默认 3600，封顶 21600": (
        "Total time limit in seconds: stop when reached, output or not; default 3600, max 21600",
        "總時長上限（秒）：不管有沒有輸出，跑滿就終止；預設 3600，上限 21600",
        "総実行時間の上限（秒）：出力の有無にかかわらず達したら終了。既定 3600、上限 21600",
        "총 실행 시간 상한(초): 출력 여부와 관계없이 도달하면 종료. 기본 3600, 최대 21600"),
    "输出行数上限，默认 200": (
        "Maximum output lines; default 200",
        "輸出行數上限，預設 200",
        "出力行数の上限。既定 200",
        "출력 줄 수 상한, 기본 200"),
    "输出字节上限，默认 16000，封顶 1 MiB": (
        "Maximum output bytes; default 16000, max 1 MiB",
        "輸出位元組上限，預設 16000，上限 1 MiB",
        "出力バイト数の上限。既定 16000、上限 1 MiB",
        "출력 바이트 상한, 기본 16000, 최대 1 MiB"),
    "-- 之后的命令与参数（原样拼成一条命令）": (
        "Command and arguments after -- (joined into one command as-is)",
        "-- 之後的指令與參數（原樣拼成一條指令）",
        "-- 以降のコマンドと引数（そのまま 1 つのコマンドに連結）",
        "-- 뒤의 명령과 인수(그대로 하나의 명령으로 연결)"),
    "在一台主机上跑一条命令": (
        "Run a command on one host",
        "在一台主機上執行一條指令",
        "1 台のホストでコマンドを実行",
        "호스트 한 대에서 명령 실행"),
    "在多台主机上并行跑同一条命令": (
        "Run the same command on several hosts in parallel",
        "在多台主機上平行執行同一條指令",
        "複数のホストで同じコマンドを並列実行",
        "여러 호스트에서 같은 명령을 병렬 실행"),
    "列出快捷命令": (
        "List Quick Commands",
        "列出快速指令",
        "クイックコマンドを一覧表示",
        "빠른 명령 목록 표시"),
    "跑一条已保存的快捷命令": (
        "Run a saved Quick Command",
        "執行一條已儲存的快速指令",
        "保存済みのクイックコマンドを実行",
        "저장된 빠른 명령 실행"),
    "快捷命令的名字或 UUID": (
        "Quick Command name or UUID",
        "快速指令的名稱或 UUID",
        "クイックコマンドの名前または UUID",
        "빠른 명령 이름 또는 UUID"),
    "覆盖目标主机，可重复": (
        "Override the target hosts; repeatable",
        "覆寫目標主機，可重複",
        "対象ホストを上書き（複数指定可）",
        "대상 호스트 재지정, 여러 번 지정 가능"),
    "用 sudo 执行：密码由 uTerm 从钥匙串自动输入，调用方拿不到（这台主机要先在 uTerm 里打开「命令行自动 sudo」）": (
        "Run with sudo: uTerm types the password from the keychain and the caller never sees it (turn on “Command-Line sudo” for the host in uTerm first)",
        "用 sudo 執行：密碼由 uTerm 從鑰匙圈自動輸入，呼叫方拿不到（這台主機要先在 uTerm 裡開啟「命令列自動 sudo」）",
        "sudo で実行：パスワードは uTerm がキーチェーンから自動入力し、呼び出し側には渡りません（先に uTerm でこのホストの「コマンドラインの自動 sudo」をオンにしてください）",
        "sudo로 실행: 비밀번호는 uTerm이 키체인에서 자동으로 입력하며 호출한 쪽에는 전달되지 않습니다(먼저 uTerm에서 이 호스트의 ‘명령줄 자동 sudo’를 켜세요)"),
    "静默超时（秒），同 run": (
        "Idle timeout in seconds, as in run",
        "靜默逾時（秒），同 run",
        "無出力タイムアウト（秒）。run と同じ",
        "무출력 제한 시간(초), run과 동일"),
    "总时长上限（秒），同 run": (
        "Total time limit in seconds, as in run",
        "總時長上限（秒），同 run",
        "総実行時間の上限（秒）。run と同じ",
        "총 실행 시간 상한(초), run과 동일"),
    "远程文件操作": (
        "Remote file operations",
        "遠端檔案操作",
        "リモートファイル操作",
        "원격 파일 작업"),
    "列目录": (
        "List a directory",
        "列出目錄",
        "ディレクトリを一覧表示",
        "디렉터리 목록 표시"),
    "看一个文件的类型、大小、权限与修改时间": (
        "Show a file's type, size, permissions, and modification time",
        "查看一個檔案的類型、大小、權限與修改時間",
        "ファイルの種類・サイズ・権限・更新日時を表示",
        "파일 종류, 크기, 권한, 수정 시간 표시"),
    "打印一个文本文件（上限 1 MiB，超限回 file_too_large，改用 get）": (
        "Print a text file (up to 1 MiB; larger returns file_too_large, use get instead)",
        "印出一個文字檔（上限 1 MiB，超過回 file_too_large，改用 get）",
        "テキストファイルを表示（上限 1 MiB。超えると file_too_large、代わりに get を使用）",
        "텍스트 파일 출력(최대 1 MiB, 초과 시 file_too_large 반환, 대신 get 사용)"),
    "下载一个文件到本地（uTerm 多通道并行，大小不限）": (
        "Download a file (uTerm transfers over parallel channels; any size)",
        "下載一個檔案到本機（uTerm 多通道平行，大小不限）",
        "ファイルをローカルにダウンロード（uTerm が複数チャネルで並列転送、サイズ無制限）",
        "파일을 로컬로 다운로드(uTerm 다중 채널 병렬 전송, 크기 제한 없음)"),
    "本地落盘路径": (
        "Local destination path",
        "本機存放路徑",
        "ローカルの保存先パス",
        "로컬 저장 경로"),
    "覆盖已存在的本地文件": (
        "Overwrite an existing local file",
        "覆寫已存在的本機檔案",
        "既存のローカルファイルを上書き",
        "기존 로컬 파일 덮어쓰기"),
    "上传一个本地文件（uTerm 多通道并行，大小不限）": (
        "Upload a local file (uTerm transfers over parallel channels; any size)",
        "上傳一個本機檔案（uTerm 多通道平行，大小不限）",
        "ローカルファイルをアップロード（uTerm が複数チャネルで並列転送、サイズ無制限）",
        "로컬 파일 업로드(uTerm 다중 채널 병렬 전송, 크기 제한 없음)"),
    "本地文件路径": (
        "Local file path",
        "本機檔案路徑",
        "ローカルファイルのパス",
        "로컬 파일 경로"),
    "远端目标路径": (
        "Remote destination path",
        "遠端目標路徑",
        "リモートの保存先パス",
        "원격 대상 경로"),
    "覆盖已存在的远端文件": (
        "Overwrite an existing remote file",
        "覆寫已存在的遠端檔案",
        "既存のリモートファイルを上書き",
        "기존 원격 파일 덮어쓰기"),
    "建目录": (
        "Create a directory",
        "建立目錄",
        "ディレクトリを作成",
        "디렉터리 생성"),
    "删文件": (
        "Delete a file",
        "刪除檔案",
        "ファイルを削除",
        "파일 삭제"),
    "删空目录": (
        "Delete an empty directory",
        "刪除空目錄",
        "空のディレクトリを削除",
        "빈 디렉터리 삭제"),
    "改名 / 移动": (
        "Rename / move",
        "重新命名 / 移動",
        "名前変更 / 移動",
        "이름 변경 / 이동"),
    "改权限": (
        "Change permissions",
        "變更權限",
        "権限を変更",
        "권한 변경"),
    "八进制，如 644": (
        "Octal, e.g. 644",
        "八進位，如 644",
        "8 進数（例：644）",
        "8진수, 예: 644"),
    "端口转发规则的增删与启停": (
        "Add, remove, start, and stop port forwarding rules",
        "連接埠轉送規則的新增、刪除與啟停",
        "ポートフォワーディングのルールを追加・削除・開始・停止",
        "포트 포워딩 규칙 추가·삭제·시작·중지"),
    "列出规则与运行状态": (
        "List rules and their status",
        "列出規則與執行狀態",
        "ルールと実行状態を一覧表示",
        "규칙과 실행 상태 목록 표시"),
    "只列这台主机的规则": (
        "Only list this host's rules",
        "只列出這台主機的規則",
        "このホストのルールだけを表示",
        "이 호스트의 규칙만 표시"),
    "启动一条规则": (
        "Start a rule",
        "啟動一條規則",
        "ルールを開始",
        "규칙 시작"),
    "停掉一条规则": (
        "Stop a rule",
        "停止一條規則",
        "ルールを停止",
        "규칙 중지"),
    "删一条规则（在跑就先停；自启的规则拒绝）": (
        "Delete a rule (stops it first if running; refuses auto-start rules)",
        "刪除一條規則（執行中就先停止；自動啟動的規則拒絕）",
        "ルールを削除（実行中なら先に停止。自動起動のルールは拒否）",
        "규칙 삭제(실행 중이면 먼저 중지, 자동 시작 규칙은 거부)"),
    "规则名或 UUID": (
        "Rule name or UUID",
        "規則名稱或 UUID",
        "ルール名または UUID",
        "규칙 이름 또는 UUID"),
    "只在这台主机的规则里找（同名规则跨主机时用）": (
        "Only look among this host's rules (for same-named rules on different hosts)",
        "只在這台主機的規則裡找（同名規則跨主機時使用）",
        "このホストのルールだけから探す（同名のルールが複数ホストにある場合）",
        "이 호스트의 규칙에서만 찾기(이름이 같은 규칙이 여러 호스트에 있을 때)"),
    "在一台主机上新建一条规则（不启动）": (
        "Create a rule on a host (doesn't start it)",
        "在一台主機上新增一條規則（不啟動）",
        "ホストに新しいルールを作成（開始はしない）",
        "호스트에 새 규칙 생성(시작하지 않음)"),
    "规则名（同一台主机上不能重名）": (
        "Rule name (unique per host)",
        "規則名稱（同一台主機上不能重複）",
        "ルール名（同じホスト内で重複不可）",
        "규칙 이름(같은 호스트 안에서 중복 불가)"),
    "local = -L，remote = -R，dynamic = -D（SOCKS5）": (
        "local = -L, remote = -R, dynamic = -D (SOCKS5)",
        "local = -L，remote = -R，dynamic = -D（SOCKS5）",
        "local = -L、remote = -R、dynamic = -D（SOCKS5）",
        "local = -L, remote = -R, dynamic = -D(SOCKS5)"),
    "监听地址。local / dynamic 开在本机，remote 开在服务器上；HOST 缺省 127.0.0.1": (
        "Listen address: local / dynamic listen on this Mac, remote on the server; HOST defaults to 127.0.0.1",
        "監聽位址。local / dynamic 開在本機，remote 開在伺服器上；HOST 預設 127.0.0.1",
        "待ち受けアドレス。local / dynamic はこの Mac、remote はサーバ上で待ち受け。HOST の既定は 127.0.0.1",
        "수신 주소. local / dynamic은 이 Mac에서, remote는 서버에서 수신. HOST 기본값 127.0.0.1"),
    "目标地址：local 是服务器能到的地址，remote 是本机能到的地址；dynamic 不给": (
        "Destination: for local, an address the server can reach; for remote, one this Mac can reach; omit for dynamic",
        "目標位址：local 是伺服器能連到的位址，remote 是本機能連到的位址；dynamic 不用給",
        "転送先アドレス：local ではサーバから届くアドレス、remote ではこの Mac から届くアドレス。dynamic では指定しない",
        "대상 주소: local은 서버에서 닿는 주소, remote는 이 Mac에서 닿는 주소, dynamic은 지정하지 않음"),
    "列出所有窗口里的终端会话": (
        "List terminal sessions in all windows",
        "列出所有視窗裡的終端機工作階段",
        "すべてのウインドウのターミナルセッションを一覧表示",
        "모든 윈도우의 터미널 세션 목록 표시"),
    "终端会话读屏 / 注入 / 开窗": (
        "Read, type into, or open terminal sessions",
        "終端機工作階段讀取畫面 / 注入 / 開視窗",
        "ターミナルセッションの画面読み取り / 入力 / ウインドウ表示",
        "터미널 세션 화면 읽기 / 입력 주입 / 윈도우 열기"),
    "读一个会话的当前屏幕（快照）": (
        "Read a session's current screen (snapshot)",
        "讀取一個工作階段的目前畫面（快照）",
        "セッションの現在の画面を読み取る（スナップショット）",
        "세션의 현재 화면 읽기(스냅숏)"),
    "会话 id 或其唯一前缀": (
        "Session id or a unique prefix of it",
        "工作階段 id 或其唯一前綴",
        "セッション id またはその一意な先頭部分",
        "세션 id 또는 고유한 앞부분"),
    "行数，默认 80": (
        "Number of lines; default 80",
        "行數，預設 80",
        "行数。既定 80",
        "줄 수, 기본 80"),
    "往一个会话注入文本": (
        "Type text into a session",
        "向一個工作階段注入文字",
        "セッションにテキストを入力",
        "세션에 텍스트 주입"),
    "要写入 PTY 的文本": (
        "Text to write to the PTY",
        "要寫入 PTY 的文字",
        "PTY に書き込むテキスト",
        "PTY에 쓸 텍스트"),
    "末尾追加回车": (
        "Append a Return at the end",
        "結尾附加 Return",
        "末尾に Return を追加",
        "끝에 Return 추가"),
    "给一台主机开一个新终端标签页；给了命令就在里面跑它（用户可在里面交互）": (
        "Open a new terminal tab for a host; given a command, run it there (the user can interact with it)",
        "為一台主機開啟新的終端機分頁；給了指令就在裡面執行（使用者可在裡面互動）",
        "ホストの新しいターミナルタブを開く。コマンドを指定するとそのタブで実行（ユーザはタブで操作可能）",
        "호스트의 새 터미널 탭 열기. 명령을 주면 그 탭에서 실행(사용자가 탭에서 상호작용 가능)"),
    "连上后在窗口里跑的整串命令（与 -- 之后的 argv 二选一）": (
        "Whole command to run in the window once connected (or give argv after --, not both)",
        "連線後在視窗裡執行的整串指令（與 -- 之後的 argv 二選一）",
        "接続後にウインドウで実行するコマンド全体（-- 以降の argv とどちらか一方）",
        "연결 후 윈도우에서 실행할 명령 전체(-- 뒤의 argv와 둘 중 하나)"),
    "-- 之后的命令与参数": (
        "Command and arguments after --",
        "-- 之後的指令與參數",
        "-- 以降のコマンドと引数",
        "-- 뒤의 명령과 인수"),
    "等 terminal open -- <命令> 跑的那条命令结束，拿退出码与输出": (
        "Wait for the command started by terminal open -- <command> to finish; get its exit code and output",
        "等 terminal open -- <指令> 執行的那條指令結束，取得結束碼與輸出",
        "terminal open -- <コマンド> で実行したコマンドの終了を待ち、終了コードと出力を取得",
        "terminal open -- <명령>으로 실행한 명령이 끝나기를 기다려 종료 코드와 출력 받기"),
    "最多等几秒，默认 90，封顶 1800；没跑完回 state=running": (
        "Maximum seconds to wait; default 90, max 1800; returns state=running if not done",
        "最多等幾秒，預設 90，上限 1800；沒跑完回 state=running",
        "最大待ち時間（秒）。既定 90、上限 1800。終わっていなければ state=running を返す",
        "최대 대기 시간(초), 기본 90, 최대 1800. 끝나지 않으면 state=running 반환"),
    "Provider（列出可远程控制的设备的网络服务）：列出、添加、移除": (
        "Providers (network services that list devices you can control remotely): list, add, remove",
        "Provider（列出可遠端控制裝置的網路服務）：列出、加入、移除",
        "Provider（遠隔操作できるデバイスを一覧にするネットワークサービス）：一覧、追加、削除",
        "Provider(원격 제어할 수 있는 기기를 나열하는 네트워크 서비스): 목록, 추가, 제거"),
    "列出添加过的 Provider 与授权状态": (
        "List the Providers you added and whether this device is authorized",
        "列出已加入的 Provider 與授權狀態",
        "追加済みの Provider と認可状態を一覧表示",
        "추가한 Provider와 승인 상태 나열"),
    "添加 Provider：在 uTerm 里确认主机，再到浏览器里批准这台设备": (
        "Add a Provider: confirm the host in uTerm, then approve this device in the browser",
        "加入 Provider：在 uTerm 裡確認主機，再到瀏覽器裡核准這台裝置",
        "Provider を追加：uTerm でホストを確認し、ブラウザでこのデバイスを承認",
        "Provider 추가: uTerm에서 호스트를 확인한 뒤 브라우저에서 이 기기를 승인"),
    "Provider 的 https:// 地址，或 uterm://provider 链接": (
        "The Provider's https:// address, or a uterm://provider link",
        "Provider 的 https:// 位址，或 uterm://provider 連結",
        "Provider の https:// アドレス、または uterm://provider リンク",
        "Provider의 https:// 주소 또는 uterm://provider 링크"),
    "拿到核对码就返回，不等浏览器里批准": (
        "Return once the code is available, without waiting for the approval in the browser",
        "拿到核對碼就返回，不等瀏覽器裡核准",
        "確認コードを受け取ったら戻り、ブラウザでの承認を待たない",
        "확인 코드를 받으면 바로 반환하고 브라우저 승인을 기다리지 않음"),
    "等正在进行的添加在浏览器里批准": (
        "Wait for the Provider being added to be approved in the browser",
        "等進行中的加入在瀏覽器裡核准",
        "進行中の追加がブラウザで承認されるのを待つ",
        "진행 중인 추가가 브라우저에서 승인되기를 기다림"),
    "最多等几秒，默认 60，封顶 600": (
        "Maximum seconds to wait; default 60, max 600",
        "最多等幾秒，預設 60，上限 600",
        "最大待ち時間（秒）。既定 60、上限 600",
        "최대 대기 시간(초), 기본 60, 최대 600"),
    "撤销这台设备的授权并移除 Provider": (
        "Revoke this device's authorization and remove the Provider",
        "撤銷這台裝置的授權並移除 Provider",
        "このデバイスの認可を取り消して Provider を削除",
        "이 기기의 승인을 취소하고 Provider 제거"),
    "Provider 的地址、名字或 id": (
        "The Provider's address, name or id",
        "Provider 的位址、名稱或 id",
        "Provider のアドレス、名前、または id",
        "Provider의 주소, 이름 또는 id"),
    "等待你在 uTerm 里确认添加这个 Provider（90 秒内）…": (
        "Waiting for you to confirm adding this Provider in uTerm (within 90 seconds)…",
        "等待你在 uTerm 裡確認加入這個 Provider（90 秒內）…",
        "uTerm でこの Provider の追加を確認するのを待っています（90 秒以内）…",
        "uTerm에서 이 Provider 추가를 확인하기를 기다리는 중(90초 이내)…"),
    "核对码：{code}": (
        "Code: {code}",
        "核對碼：{code}",
        "確認コード：{code}",
        "확인 코드: {code}"),
    "浏览器没有打开时，访问 {url}": (
        "If the browser did not open, go to {url}",
        "瀏覽器沒有開啟時，前往 {url}",
        "ブラウザが開かない場合は {url} を開く",
        "브라우저가 열리지 않으면 {url}에 접속"),
    "自建中继：安装命令、导入配置、测试连通": (
        "Self-hosted relay: install command, import config, test connectivity",
        "自架中繼：安裝指令、匯入設定、測試連線",
        "セルフホストのリレー：インストールコマンド、設定の読み込み、接続テスト",
        "자체 호스팅 릴레이: 설치 명령, 설정 가져오기, 연결 테스트"),
    "让 uTerm 经 SFTP 读主机上安装脚本写的设备配置并存进钥匙串（密钥不经过本客户端）": (
        "Have uTerm read, over SFTP, the device config written by the install script on the host and save it to the keychain (keys never pass through this client)",
        "讓 uTerm 經 SFTP 讀取主機上安裝腳本寫的裝置設定並存進鑰匙圈（金鑰不經過本用戶端）",
        "ホスト上でインストールスクリプトが書き出したデバイス設定を uTerm が SFTP で読み取り、キーチェーンに保存（鍵はこのクライアントを経由しない）",
        "호스트에서 설치 스크립트가 쓴 기기 설정을 uTerm이 SFTP로 읽어 키체인에 저장(키는 이 클라이언트를 거치지 않음)"),
    "装着中继的主机名或 UUID": (
        "Name or UUID of the host running the relay",
        "安裝了中繼的主機名稱或 UUID",
        "リレーをインストールしたホストの名前または UUID",
        "릴레이가 설치된 호스트 이름 또는 UUID"),
    "设备配置在远端的路径，默认 ~/.config/uterm-relay/client.json": (
        "Remote path of the device config; default ~/.config/uterm-relay/client.json",
        "裝置設定在遠端的路徑，預設 ~/.config/uterm-relay/client.json",
        "デバイス設定のリモートパス。既定 ~/.config/uterm-relay/client.json",
        "기기 설정의 원격 경로, 기본 ~/.config/uterm-relay/client.json"),
    "已经导入了另一台中继时换成这一台": (
        "Replace a previously imported relay with this one",
        "已經匯入另一台中繼時換成這一台",
        "別のリレーを読み込み済みの場合はこれに置き換える",
        "다른 릴레이를 이미 가져온 경우 이것으로 교체"),
    "从这台 Mac 测已导入的中继：TCP、成员认证、UDP，附带版本": (
        "Test the imported relay from this Mac: TCP, member auth, UDP, plus its version",
        "從這台 Mac 測試已匯入的中繼：TCP、成員驗證、UDP，附帶版本",
        "読み込み済みのリレーをこの Mac からテスト：TCP、メンバー認証、UDP、バージョン",
        "가져온 릴레이를 이 Mac에서 테스트: TCP, 멤버 인증, UDP, 버전"),
    "打印在服务器上安装 / 更新中继的那一行命令（安装脚本放在哪由这个 uTerm 构建决定）": (
        "Print the one-line command that installs / updates the relay on a server (where the install script lives depends on this uTerm build)",
        "印出在伺服器上安裝 / 更新中繼的那一行指令（安裝腳本放在哪由這個 uTerm 建置決定）",
        "サーバにリレーをインストール / アップデートする 1 行のコマンドを表示（インストールスクリプトの場所はこの uTerm のビルドで決まる）",
        "서버에 릴레이를 설치 / 업데이트하는 한 줄 명령 출력(설치 스크립트 위치는 이 uTerm 빌드가 결정)"),
    "给要输 sudo 密码的终端用（curl … | sudo sh）；缺省是 root 直接跑、其他用户 sudo -n 的版本": (
        "For a terminal where you'll type the sudo password (curl … | sudo sh); by default prints the version that runs directly as root and with sudo -n otherwise",
        "給要輸入 sudo 密碼的終端機用（curl … | sudo sh）；預設是 root 直接執行、其他使用者 sudo -n 的版本",
        "sudo のパスワードを入力するターミナル向け（curl … | sudo sh）。既定は root ならそのまま、それ以外は sudo -n で実行する版",
        "sudo 암호를 입력할 터미널용(curl … | sudo sh). 기본값은 root면 바로 실행, 다른 사용자는 sudo -n으로 실행하는 버전"),
    "-- 之后是安装脚本的参数，缺省 install；例：-- update": (
        "Install script arguments after --; default install; e.g. -- update",
        "-- 之後是安裝腳本的參數，預設 install；例：-- update",
        "-- 以降はインストールスクリプトの引数。既定 install。例：-- update",
        "-- 뒤는 설치 스크립트 인수, 기본 install. 예: -- update"),
    "松开命令行连接池对主机的持有": (
        "Release the CLI connection pool's hold on a host",
        "放開命令列連線池對主機的持有",
        "CLI 接続プールが保持しているホストの接続を解放",
        "CLI 연결 풀이 잡고 있는 호스트 연결 해제"),
    "不给就释放全部": (
        "Omit to release all",
        "不給就釋放全部",
        "省略するとすべて解放",
        "생략하면 모두 해제"),
    "列出配对过的 Mac 与 Provider 列出的 Mac（访问它们的文件、跑命令，不需要 SSH）": (
        "List paired Macs and Macs listed by Providers (access their files and run commands, no SSH needed)",
        "列出配對過的 Mac 與 Provider 列出的 Mac（存取它們的檔案、執行指令，不需要 SSH）",
        "ペアリング済みの Mac と Provider が一覧に出す Mac を表示（ファイルへのアクセスとコマンドの実行。SSH 不要）",
        "페어링된 Mac과 Provider가 나열한 Mac 목록 표시(파일 접근·명령 실행, SSH 불필요)"),
    "配对过的 Mac：读写文件、搜代码、跑命令": (
        "Paired Macs: read and write files, search code, run commands",
        "配對過的 Mac：讀寫檔案、搜尋程式碼、執行指令",
        "ペアリング済みの Mac：ファイルの読み書き、コード検索、コマンド実行",
        "페어링된 Mac: 파일 읽기·쓰기, 코드 검색, 명령 실행"),
    "Mac 的名字或 id（见 utermctl macs）。不写 = 此刻正在用这个终端的那台设备（只在被别的设备远程控制着的 uTerm 终端里有意义）": (
        "Mac name or id (see utermctl macs). Omit to target the device currently using this terminal (only meaningful in a uTerm terminal under Remote Control from another device)",
        "Mac 的名稱或 id（見 utermctl macs）。不寫 = 此刻正在使用這個終端機的那台裝置（只在被其他裝置遠端控制中的 uTerm 終端機裡有意義）",
        "Mac の名前または id（utermctl macs を参照）。省略すると、いまこのターミナルを使っているデバイス（別のデバイスからリモート操作されている uTerm のターミナル内でのみ有効）",
        "Mac 이름 또는 id(utermctl macs 참고). 생략하면 지금 이 터미널을 사용 중인 기기(다른 기기에서 원격 제어 중인 uTerm 터미널 안에서만 의미 있음)"),
    "连隐藏文件一起": (
        "Include hidden files",
        "連同隱藏檔案",
        "隠しファイルも含める",
        "숨김 파일 포함"),
    "不按 .gitignore 过滤": (
        "Don't filter by .gitignore",
        "不依 .gitignore 過濾",
        ".gitignore で除外しない",
        ".gitignore로 거르지 않음"),
    "打印一个文本文件（上限 1 MiB；更大的用 read 读一段或 get 下载）": (
        "Print a text file (up to 1 MiB; for larger files, read part with read or download with get)",
        "印出一個文字檔（上限 1 MiB；更大的用 read 讀一段或 get 下載）",
        "テキストファイルを表示（上限 1 MiB。それより大きければ read で一部を読むか get でダウンロード）",
        "텍스트 파일 출력(최대 1 MiB, 더 크면 read로 일부 읽기 또는 get으로 다운로드)"),
    "读文件的一段：按行（--lines / --head / --tail）或按字节（--offset / --length）": (
        "Read part of a file: by line (--lines / --head / --tail) or by byte (--offset / --length)",
        "讀取檔案的一段：依行（--lines / --head / --tail）或依位元組（--offset / --length）",
        "ファイルの一部を読む：行単位（--lines / --head / --tail）またはバイト単位（--offset / --length）",
        "파일 일부 읽기: 줄 단위(--lines / --head / --tail) 또는 바이트 단위(--offset / --length)"),
    "第 A 行到第 B 行（从 1 起，两端都含；B 可省）": (
        "Lines A through B (1-based, inclusive; B optional)",
        "第 A 行到第 B 行（從 1 起，兩端都含；B 可省略）",
        "A 行目から B 行目まで（1 始まり、両端を含む。B は省略可）",
        "A번째 줄부터 B번째 줄까지(1부터, 양 끝 포함, B 생략 가능)"),
    "开头 N 行": (
        "First N lines",
        "開頭 N 行",
        "先頭 N 行",
        "처음 N줄"),
    "最后 N 行": (
        "Last N lines",
        "最後 N 行",
        "末尾 N 行",
        "마지막 N줄"),
    "按字节读：起点": (
        "Byte read: start offset",
        "依位元組讀取：起點",
        "バイト単位の読み取り：開始位置",
        "바이트 단위 읽기: 시작 위치"),
    "按字节读：长度，封顶 1 MiB": (
        "Byte read: length, max 1 MiB",
        "依位元組讀取：長度，上限 1 MiB",
        "バイト単位の読み取り：長さ。上限 1 MiB",
        "바이트 단위 읽기: 길이, 최대 1 MiB"),
    "按行读时内容的字节上限，默认 256 KiB": (
        "Byte limit for line reads; default 256 KiB",
        "依行讀取時內容的位元組上限，預設 256 KiB",
        "行単位で読むときの内容のバイト上限。既定 256 KiB",
        "줄 단위 읽기 시 내용의 바이트 상한, 기본 256 KiB"),
    "在目录里搜文件内容（正则；默认跳过 .gitignore 里的和二进制文件）": (
        "Search file contents in a directory (regex; skips .gitignore'd and binary files by default)",
        "在目錄裡搜尋檔案內容（正規表示式；預設略過 .gitignore 裡的和二進位檔案）",
        "ディレクトリ内でファイルの内容を検索（正規表現。既定で .gitignore 対象とバイナリファイルはスキップ）",
        "디렉터리에서 파일 내용 검색(정규식, 기본으로 .gitignore 대상과 바이너리 파일은 건너뜀)"),
    "按字面量搜，不当正则": (
        "Search for the literal text, not a regex",
        "依字面搜尋，不當成正規表示式",
        "正規表現ではなく文字列そのままで検索",
        "정규식이 아닌 문자 그대로 검색"),
    "只搜名字匹配的文件，可重复": (
        "Only search files whose names match; repeatable",
        "只搜尋名稱符合的檔案，可重複",
        "名前が一致するファイルだけを検索（複数指定可）",
        "이름이 일치하는 파일만 검색, 여러 번 지정 가능"),
    "跳过名字匹配的文件，可重复": (
        "Skip files whose names match; repeatable",
        "略過名稱符合的檔案，可重複",
        "名前が一致するファイルをスキップ（複数指定可）",
        "이름이 일치하는 파일 건너뜀, 여러 번 지정 가능"),
    "每处匹配前后各带 N 行": (
        "Show N lines before and after each match",
        "每處符合前後各帶 N 行",
        "一致箇所ごとに前後 N 行を表示",
        "일치하는 곳마다 앞뒤 N줄 표시"),
    "最多回多少处，默认 200，封顶 2000": (
        "Maximum matches to return; default 200, max 2000",
        "最多回傳幾處，預設 200，上限 2000",
        "返す一致件数の上限。既定 200、上限 2000",
        "반환할 최대 일치 수, 기본 200, 최대 2000"),
    "按名字找文件 / 目录": (
        "Find files / directories by name",
        "依名稱尋找檔案 / 目錄",
        "名前でファイル / ディレクトリを検索",
        "이름으로 파일 / 디렉터리 찾기"),
    "名字的通配符，如 '*.swift'": (
        "Name glob, e.g. '*.swift'",
        "名稱的萬用字元，如 '*.swift'",
        "名前のワイルドカード（例：'*.swift'）",
        "이름 와일드카드, 예: '*.swift'"),
    "只要文件（f）或只要目录（d）": (
        "Files only (f) or directories only (d)",
        "只要檔案（f）或只要目錄（d）",
        "ファイルのみ（f）またはディレクトリのみ（d）",
        "파일만(f) 또는 디렉터리만(d)"),
    "最多往下几层": (
        "Maximum depth",
        "最多往下幾層",
        "最大の深さ",
        "최대 깊이"),
    "只要最近这么多秒内改过的": (
        "Only items modified within this many seconds",
        "只要最近這麼多秒內修改過的",
        "この秒数以内に変更されたものだけ",
        "최근 이 초 이내에 수정된 것만"),
    "每个文件带 sha256": (
        "Include each file's sha256",
        "每個檔案附 sha256",
        "各ファイルの sha256 を含める",
        "파일마다 sha256 포함"),
    "最多回多少项，默认 500，封顶 5000": (
        "Maximum items to return; default 500, max 5000",
        "最多回傳幾項，預設 500，上限 5000",
        "返す項目数の上限。既定 500、上限 5000",
        "반환할 최대 항목 수, 기본 500, 최대 5000"),
    "目录树（文本）": (
        "Directory tree (text)",
        "目錄樹（文字）",
        "ディレクトリツリー（テキスト）",
        "디렉터리 트리(텍스트)"),
    "层数，默认 3": (
        "Depth; default 3",
        "層數，預設 3",
        "階層数。既定 3",
        "깊이, 기본 3"),
    "最多多少项，默认 400": (
        "Maximum items; default 400",
        "最多幾項，預設 400",
        "項目数の上限。既定 400",
        "최대 항목 수, 기본 400"),
    "算一个文件的 sha256": (
        "Compute a file's sha256",
        "計算一個檔案的 sha256",
        "ファイルの sha256 を計算",
        "파일의 sha256 계산"),
    "一个目录占多少空间": (
        "Show how much space a directory uses",
        "一個目錄佔用多少空間",
        "ディレクトリの使用容量を表示",
        "디렉터리가 차지하는 공간 표시"),
    "所在磁盘的可用空间": (
        "Show free space on the containing disk",
        "所在磁碟的可用空間",
        "そのディスクの空き容量を表示",
        "해당 디스크의 사용 가능 공간 표시"),
    "下载一个文件（-r 下载整个目录）": (
        "Download a file (-r downloads a whole directory)",
        "下載一個檔案（-r 下載整個目錄）",
        "ファイルをダウンロード（-r でディレクトリ全体）",
        "파일 다운로드(-r이면 디렉터리 전체)"),
    "下载整个目录": (
        "Download the whole directory",
        "下載整個目錄",
        "ディレクトリ全体をダウンロード",
        "디렉터리 전체 다운로드"),
    "上传一个本地文件（-r 上传整个目录）": (
        "Upload a local file (-r uploads a whole directory)",
        "上傳一個本機檔案（-r 上傳整個目錄）",
        "ローカルファイルをアップロード（-r でディレクトリ全体）",
        "로컬 파일 업로드(-r이면 디렉터리 전체)"),
    "那台 Mac 上的目标路径": (
        "Destination path on that Mac",
        "那台 Mac 上的目標路徑",
        "相手の Mac 上の保存先パス",
        "그 Mac의 대상 경로"),
    "上传整个目录": (
        "Upload the whole directory",
        "上傳整個目錄",
        "ディレクトリ全体をアップロード",
        "디렉터리 전체 업로드"),
    "把一个目录同步过去 / 同步回来：只传大小或修改时间不一样的文件": (
        "Sync a directory there / back: only transfer files whose size or modification time differ",
        "把一個目錄同步過去 / 同步回來：只傳大小或修改時間不同的檔案",
        "ディレクトリを相手へ / 手元へ同期：サイズか更新日時が異なるファイルだけを転送",
        "디렉터리를 보내거나 / 받아서 동기화: 크기나 수정 시간이 다른 파일만 전송"),
    "up：本地 → 那台 Mac；down：反过来": (
        "up: local → that Mac; down: the reverse",
        "up：本機 → 那台 Mac；down：反過來",
        "up：ローカル → 相手の Mac、down：その逆",
        "up: 로컬 → 그 Mac, down: 반대"),
    "本地目录": (
        "Local directory",
        "本機目錄",
        "ローカルのディレクトリ",
        "로컬 디렉터리"),
    "那台 Mac 上的目录": (
        "Directory on that Mac",
        "那台 Mac 上的目錄",
        "相手の Mac 上のディレクトリ",
        "그 Mac의 디렉터리"),
    "目标里多出来的文件删掉（up 时移进那台 Mac 的废纸篓）": (
        "Delete extra files in the destination (with up, they're moved to that Mac's Trash)",
        "刪除目標裡多出來的檔案（up 時移到那台 Mac 的垃圾桶）",
        "転送先にしかないファイルを削除（up では相手の Mac のゴミ箱に移動）",
        "대상에만 있는 파일 삭제(up이면 그 Mac의 휴지통으로 이동)"),
    "大小相同、时间不同的文件先比 sha256，一样就不传": (
        "For files with the same size but different times, compare sha256 first and skip if identical",
        "大小相同、時間不同的檔案先比對 sha256，一樣就不傳",
        "サイズが同じで日時が異なるファイルは先に sha256 を比較し、同じなら転送しない",
        "크기는 같고 시간이 다른 파일은 먼저 sha256을 비교해 같으면 전송하지 않음"),
    "只列要做什么，不动文件": (
        "Only list what would be done; don't touch files",
        "只列出要做什麼，不動檔案",
        "実行内容を表示するだけで、ファイルは変更しない",
        "할 일만 나열하고 파일은 건드리지 않음"),
    "跳过名字匹配的文件或目录，可重复": (
        "Skip files or directories whose names match; repeatable",
        "略過名稱符合的檔案或目錄，可重複",
        "名前が一致するファイルまたはディレクトリをスキップ（複数指定可）",
        "이름이 일치하는 파일 또는 디렉터리 건너뜀, 여러 번 지정 가능"),
    "连上级目录一起建；已存在不算错": (
        "Create parent directories too; not an error if it exists",
        "連同上層目錄一起建立；已存在不算錯誤",
        "親ディレクトリもまとめて作成。既存でもエラーにしない",
        "상위 디렉터리도 함께 생성, 이미 있어도 오류 아님"),
    "删文件（-r 删整个目录；想留后路用 trash）": (
        "Delete a file (-r deletes a whole directory; use trash to keep a way back)",
        "刪除檔案（-r 刪除整個目錄；想留後路用 trash）",
        "ファイルを削除（-r でディレクトリ全体。元に戻せるようにするなら trash）",
        "파일 삭제(-r이면 디렉터리 전체, 되돌릴 여지를 남기려면 trash)"),
    "移到废纸篓（能从废纸篓放回）": (
        "Move to Trash (can be put back from the Trash)",
        "移到垃圾桶（可從垃圾桶放回）",
        "ゴミ箱に入れる（ゴミ箱から戻せる）",
        "휴지통으로 이동(휴지통에서 복원 가능)"),
    "复制（目录整个复制）": (
        "Copy (directories are copied whole)",
        "複製（目錄整個複製）",
        "コピー（ディレクトリは丸ごとコピー）",
        "복사(디렉터리는 통째로 복사)"),
    "目标已存在时覆盖": (
        "Overwrite if the destination exists",
        "目標已存在時覆寫",
        "転送先が既にあれば上書き",
        "대상이 이미 있으면 덮어쓰기"),
    "建符号链接": (
        "Create a symbolic link",
        "建立符號連結",
        "シンボリックリンクを作成",
        "심볼릭 링크 생성"),
    "链接指向哪里": (
        "Where the link points",
        "連結指向哪裡",
        "リンクの指す先",
        "링크가 가리킬 곳"),
    "链接放在哪里": (
        "Where to put the link",
        "連結放在哪裡",
        "リンクを置く場所",
        "링크를 둘 곳"),
    "已存在时替换": (
        "Replace if it exists",
        "已存在時取代",
        "既にあれば置き換える",
        "이미 있으면 교체"),
    "看符号链接指向哪里": (
        "Show where a symbolic link points",
        "查看符號連結指向哪裡",
        "シンボリックリンクの指す先を表示",
        "심볼릭 링크가 가리키는 곳 표시"),
    "建空文件 / 更新修改时间": (
        "Create an empty file / update the modification time",
        "建立空檔案 / 更新修改時間",
        "空ファイルを作成 / 更新日時を更新",
        "빈 파일 생성 / 수정 시간 갱신"),
    "写一个文本文件（内容来自 --text、--file 或标准输入）；默认只肯新建": (
        "Write a text file (content from --text, --file, or stdin); only creates new files by default",
        "寫入一個文字檔（內容來自 --text、--file 或標準輸入）；預設只肯新建",
        "テキストファイルを書き込む（内容は --text、--file、または標準入力から）。既定では新規作成のみ",
        "텍스트 파일 쓰기(내용은 --text, --file 또는 표준 입력에서). 기본으로 새 파일만 생성"),
    "要写的内容": (
        "Content to write",
        "要寫入的內容",
        "書き込む内容",
        "쓸 내용"),
    "从这个本地文件读内容": (
        "Read the content from this local file",
        "從這個本機檔案讀取內容",
        "このローカルファイルから内容を読む",
        "이 로컬 파일에서 내용 읽기"),
    "覆盖已存在的文件": (
        "Overwrite an existing file",
        "覆寫已存在的檔案",
        "既存のファイルを上書き",
        "기존 파일 덮어쓰기"),
    "只有文件现在的 sha256 是这个才写（防止盖掉别人的改动）": (
        "Only write if the file's current sha256 is this (avoids clobbering someone else's changes)",
        "只有檔案目前的 sha256 是這個才寫入（防止蓋掉別人的修改）",
        "ファイルの現在の sha256 がこれと一致するときだけ書き込む（他人の変更を上書きしないため）",
        "파일의 현재 sha256이 이 값일 때만 쓰기(다른 사람의 변경을 덮어쓰지 않도록)"),
    "新文件的权限，八进制": (
        "Permissions for a new file, in octal",
        "新檔案的權限，八進位",
        "新しいファイルの権限（8 進数）",
        "새 파일 권한, 8진수"),
    "把文件里的一段文字换成另一段（要换的文字必须只出现一次，除非 --all）": (
        "Replace a piece of text in a file with another (the text must occur exactly once unless --all)",
        "把檔案裡的一段文字換成另一段（要換的文字必須只出現一次，除非 --all）",
        "ファイル内のテキストを別のテキストに置き換える（置換対象は 1 回だけ出現している必要あり。--all を除く）",
        "파일의 텍스트 일부를 다른 텍스트로 바꾸기(--all이 아니면 바꿀 텍스트가 정확히 한 번만 나와야 함)"),
    "原文，一字不差": (
        "Original text, exactly",
        "原文，一字不差",
        "元のテキスト（完全一致）",
        "원래 텍스트, 정확히 일치"),
    "换成什么": (
        "Replacement text",
        "換成什麼",
        "置き換え後のテキスト",
        "바꿀 텍스트"),
    "出现几次换几次": (
        "Replace every occurrence",
        "出現幾次換幾次",
        "すべての出現箇所を置き換える",
        "나오는 곳을 모두 바꾸기"),
    "打一个 unified diff（来自 --file 或标准输入）": (
        "Apply a unified diff (from --file or stdin)",
        "套用一個 unified diff（來自 --file 或標準輸入）",
        "unified diff を適用（--file または標準入力から）",
        "unified diff 적용(--file 또는 표준 입력에서)"),
    "在哪个目录下打，默认主目录": (
        "Directory to apply it in; default home directory",
        "在哪個目錄下套用，預設主目錄",
        "適用するディレクトリ。既定はホームディレクトリ",
        "적용할 디렉터리, 기본 홈 디렉터리"),
    "本地的 diff 文件": (
        "Local diff file",
        "本機的 diff 檔案",
        "ローカルの diff ファイル",
        "로컬 diff 파일"),
    "去掉路径前几段，同 patch -p，默认 1": (
        "Strip leading path components, as patch -p; default 1",
        "去掉路徑前幾段，同 patch -p，預設 1",
        "パスの先頭から取り除く要素数（patch -p と同じ）。既定 1",
        "경로 앞부분 제거 개수, patch -p와 동일, 기본 1"),
    "只检查能不能打上": (
        "Only check whether it applies",
        "只檢查能不能套用",
        "適用できるかどうかだけを確認",
        "적용 가능한지만 확인"),
    "扩展属性：list / get / set / remove": (
        "Extended attributes: list / get / set / remove",
        "延伸屬性：list / get / set / remove",
        "拡張属性：list / get / set / remove",
        "확장 속성: list / get / set / remove"),
    "那台设备给这台 Mac 开放了哪些目录（整台 Mac，还是几个共享文件夹）": (
        "Which directories that device shares with this Mac (the whole Mac, or a few shared folders)",
        "那台裝置向這台 Mac 開放了哪些目錄（整台 Mac，還是幾個共享檔案夾）",
        "相手のデバイスがこの Mac に公開しているディレクトリ（Mac 全体か、いくつかの共有フォルダか）",
        "그 기기가 이 Mac에 공개한 디렉터리(Mac 전체인지, 몇 개의 공유 폴더인지)"),
    "等一个文件或目录有变化": (
        "Wait for a file or directory to change",
        "等待一個檔案或目錄有變化",
        "ファイルまたはディレクトリの変化を待つ",
        "파일 또는 디렉터리 변경 대기"),
    "最多等几秒，默认 30，封顶 600": (
        "Maximum seconds to wait; default 30, max 600",
        "最多等幾秒，預設 30，上限 600",
        "最大待ち時間（秒）。既定 30、上限 600",
        "최대 대기 시간(초), 기본 30, 최대 600"),
    "在那台 Mac 上跑一条命令（登录 shell，没有 stdin）": (
        "Run a command on that Mac (login shell, no stdin)",
        "在那台 Mac 上執行一條指令（登入 shell，沒有 stdin）",
        "相手の Mac でコマンドを実行（ログインシェル、stdin なし）",
        "그 Mac에서 명령 실행(로그인 셸, stdin 없음)"),
    "在哪个目录下跑，默认主目录": (
        "Directory to run in; default home directory",
        "在哪個目錄下執行，預設主目錄",
        "実行するディレクトリ。既定はホームディレクトリ",
        "실행할 디렉터리, 기본 홈 디렉터리"),
    "静默超时（秒），默认 60，封顶 1800": (
        "Idle timeout in seconds; default 60, max 1800",
        "靜默逾時（秒），預設 60，上限 1800",
        "無出力タイムアウト（秒）。既定 60、上限 1800",
        "무출력 제한 시간(초), 기본 60, 최대 1800"),
    "总时长上限（秒），默认 3600，封顶 21600": (
        "Total time limit in seconds; default 3600, max 21600",
        "總時長上限（秒），預設 3600，上限 21600",
        "総実行時間の上限（秒）。既定 3600、上限 21600",
        "총 실행 시간 상한(초), 기본 3600, 최대 21600"),
    "断点续传：按续传状态文件补没传完的区间（与 --force 互斥）": (
        "Resume: transfer only the ranges missing according to the resume-state file (can't be combined with --force)",
        "斷點續傳：依續傳狀態檔補上沒傳完的區段（與 --force 互斥）",
        "中断箇所から再開：再開状態ファイルに基づき未転送の範囲だけを転送（--force とは併用不可）",
        "이어받기: 이어받기 상태 파일에 따라 남은 구간만 전송(--force와 함께 쓸 수 없음)"),
    "uTerm 用几条 SFTP 通道并行传，1–{max}，默认 {default}": (
        "Number of parallel SFTP channels uTerm uses, 1–{max}; default {default}",
        "uTerm 用幾條 SFTP 通道平行傳輸，1–{max}，預設 {default}",
        "uTerm が並列に使う SFTP チャネル数。1–{max}、既定 {default}",
        "uTerm이 병렬로 쓰는 SFTP 채널 수, 1–{max}, 기본 {default}"),
    "传完不比对 sha256（默认对 8 MiB 以上的文件校验）": (
        "Skip the sha256 comparison afterward (by default files of 8 MiB or more are verified)",
        "傳完不比對 sha256（預設對 8 MiB 以上的檔案驗證）",
        "転送後に sha256 を比較しない（既定では 8 MiB 以上のファイルを検証）",
        "전송 후 sha256 비교 생략(기본으로 8 MiB 이상 파일은 검증)"),
    "不刷进度行（结束仍打一行汇总到 stderr）": (
        "Don't show the progress line (a summary line still goes to stderr at the end)",
        "不顯示進度行（結束時仍印一行摘要到 stderr）",
        "進捗行を表示しない（終了時の要約 1 行は stderr に出力）",
        "진행 줄을 표시하지 않음(끝나면 요약 한 줄은 stderr에 출력)"),
    "{flag} 写成 [IPv6]:PORT：{text}": (
        "Write {flag} as [IPv6]:PORT: {text}",
        "{flag} 要寫成 [IPv6]:PORT：{text}",
        "{flag} は [IPv6]:PORT の形式で指定してください：{text}",
        "{flag}은(는) [IPv6]:PORT 형식으로 쓰세요: {text}"),
    "{flag} 里的 IPv6 地址要加方括号，如 [::1]:8080：{text}": (
        "IPv6 addresses in {flag} need brackets, e.g. [::1]:8080: {text}",
        "{flag} 裡的 IPv6 位址要加方括號，如 [::1]:8080：{text}",
        "{flag} の IPv6 アドレスは角かっこで囲んでください（例：[::1]:8080）：{text}",
        "{flag}의 IPv6 주소는 대괄호로 감싸야 합니다(예: [::1]:8080): {text}"),
    "{flag} 的端口需在 1–65535 之间：{text}": (
        "The port in {flag} must be between 1 and 65535: {text}",
        "{flag} 的連接埠需介於 1–65535：{text}",
        "{flag} のポートは 1–65535 の範囲で指定してください：{text}",
        "{flag}의 포트는 1–65535 사이여야 합니다: {text}"),
    "{flag} 要写成 HOST:PORT：{text}": (
        "Write {flag} as HOST:PORT: {text}",
        "{flag} 要寫成 HOST:PORT：{text}",
        "{flag} は HOST:PORT の形式で指定してください：{text}",
        "{flag}은(는) HOST:PORT 형식으로 쓰세요: {text}"),
    "dynamic（SOCKS5）规则没有固定目标，不要给 --dest": (
        "Dynamic (SOCKS5) rules have no fixed destination; don't pass --dest",
        "dynamic（SOCKS5）規則沒有固定目標，不要給 --dest",
        "dynamic（SOCKS5）ルールには固定の転送先がないため、--dest は指定しないでください",
        "dynamic(SOCKS5) 규칙에는 고정 대상이 없으니 --dest를 주지 마세요"),
    "{kind} 规则需要 --dest HOST:PORT": (
        "{kind} rules need --dest HOST:PORT",
        "{kind} 規則需要 --dest HOST:PORT",
        "{kind} ルールには --dest HOST:PORT が必要です",
        "{kind} 규칙에는 --dest HOST:PORT가 필요합니다"),
    "-c 与 -- 之后的命令只能给一个": (
        "Give either -c or a command after --, not both",
        "-c 與 -- 之後的指令只能給一個",
        "-c と -- 以降のコマンドは、どちらか一方だけを指定してください",
        "-c와 -- 뒤의 명령 중 하나만 주세요"),
    "缺少命令：用 -c \"…\" 或在 -- 之后写命令": (
        "Missing command: use -c \"…\" or put the command after --",
        "缺少指令：用 -c \"…\" 或在 -- 之後寫指令",
        "コマンドがありません：-c \"…\" を使うか、-- の後にコマンドを書いてください",
        "명령이 없습니다: -c \"…\"를 쓰거나 -- 뒤에 명령을 쓰세요"),
    "socket 文件还在但没有进程在监听（{paths}）。uTerm 多半正在重启或刚被强制退出 —— 等它起来后重试一次；若 uTerm 确实没在运行，这个文件会在下次启动时自动清掉。": (
        "The socket file exists but nothing is listening ({paths}). uTerm is probably restarting or was just force-quit — retry once it's back up; if uTerm really isn't running, the file is cleaned up the next time it starts.",
        "socket 檔案還在但沒有程序在監聽（{paths}）。uTerm 多半正在重新啟動或剛被強制結束 —— 等它啟動後重試一次；若 uTerm 確實沒在執行，這個檔案會在下次啟動時自動清除。",
        "socket ファイルはありますが、待ち受けているプロセスがありません（{paths}）。uTerm が再起動中か、強制終了された直後と思われます —— 起動を待ってからもう一度試してください。uTerm が本当に起動していない場合、このファイルは次回の起動時に自動的に削除されます。",
        "socket 파일은 있지만 수신 중인 프로세스가 없습니다({paths}). uTerm이 재시작 중이거나 방금 강제 종료된 것 같습니다 —— 다시 뜨면 한 번 더 시도하세요. uTerm이 정말 실행 중이 아니라면 이 파일은 다음 실행 때 자동으로 정리됩니다."),
    "、": (
        ", ",
        "、",
        "、",
        ", "),
    " 按需启动没成功：{error}": (
        " On-demand launch failed: {error}",
        " 依需求啟動沒成功：{error}",
        " オンデマンド起動に失敗しました：{error}",
        " 요청 시 실행에 실패했습니다: {error}"),
    "uTerm 的 IPC socket 不存在（试过 {paths}）。确认 uTerm 正在运行，且设置 ▸ 命令行与技能 里已打开「启用命令行接口」。": (
        "uTerm's IPC socket doesn't exist (tried {paths}). Make sure uTerm is running and “Enable Command-Line Interface” is on in Settings ▸ Command Line & Skills.",
        "uTerm 的 IPC socket 不存在（試過 {paths}）。請確認 uTerm 正在執行，且「設定 ▸ 命令列與技能」裡已開啟「啟用命令列介面」。",
        "uTerm の IPC socket が見つかりません（{paths} を確認）。uTerm が起動していて、「設定 ▸ コマンドラインとスキル」で「コマンドラインインターフェイスを有効にする」がオンになっているか確認してください。",
        "uTerm의 IPC socket이 없습니다({paths} 확인함). uTerm이 실행 중이고 설정 ▸ 명령줄 및 스킬에서 '명령줄 인터페이스 활성화'가 켜져 있는지 확인하세요."),
    "uTerm 连续 {seconds} 秒没有任何回应（处理中每 10 秒一次的心跳也没有），多半是 uTerm 本身卡住了；请求可能已经执行了一部分。": (
        "uTerm hasn't responded for {seconds} seconds (not even the heartbeat it sends every 10 seconds while working); uTerm itself is probably stuck. The request may have partly run.",
        "uTerm 連續 {seconds} 秒沒有任何回應（處理中每 10 秒一次的心跳也沒有），多半是 uTerm 本身卡住了；請求可能已經執行了一部分。",
        "uTerm から {seconds} 秒間まったく応答がありません（処理中に 10 秒ごとに送るハートビートもありません）。uTerm 自体が固まっている可能性があります。リクエストは一部実行済みかもしれません。",
        "uTerm이 {seconds}초 동안 아무 응답이 없습니다(처리 중 10초마다 보내는 하트비트도 없음). uTerm 자체가 멈춘 것 같습니다. 요청이 일부 실행되었을 수 있습니다."),
    "uTerm IPC 返回了空响应或读不懂的内容": (
        "uTerm IPC returned an empty or unreadable response",
        "uTerm IPC 回傳了空的回應或無法解讀的內容",
        "uTerm IPC から空の応答または解釈できない内容が返されました",
        "uTerm IPC가 빈 응답 또는 읽을 수 없는 내용을 반환했습니다"),
    "--parallel 要在 1–{max} 之间，实得 {value}": (
        "--parallel must be between 1 and {max}, got {value}",
        "--parallel 要介於 1–{max}，實際為 {value}",
        "--parallel は 1–{max} の範囲で指定してください（指定値 {value}）",
        "--parallel은 1–{max} 사이여야 합니다(받은 값 {value})"),
    "续传状态文件写不了（{error}）—— 这趟传完之前断了就没法 --resume": (
        "Can't write the resume-state file ({error}) — if this transfer breaks before finishing, --resume won't be possible",
        "續傳狀態檔寫不了（{error}）—— 這趟傳完之前中斷就沒辦法 --resume",
        "再開状態ファイルを書き込めません（{error}）—— この転送が完了前に途切れると --resume できません",
        "이어받기 상태 파일을 쓸 수 없습니다({error}) —— 이번 전송이 끝나기 전에 끊기면 --resume할 수 없습니다"),
    "没有续传状态（{note}）—— 删掉 {target} 整份重传": (
        "No resume state ({note}) — delete {target} and transfer it again in full",
        "沒有續傳狀態（{note}）—— 刪除 {target} 整份重傳",
        "再開状態がありません（{note}）—— {target} を削除して最初から転送し直してください",
        "이어받기 상태가 없습니다({note}) —— {target}을(를) 지우고 처음부터 다시 전송하세요"),
    "还没有任何区间完成 —— 整份重传（目标已存在时加 --force）": (
        "No ranges finished yet — transfer it again in full (add --force if the destination exists)",
        "還沒有任何區段完成 —— 整份重傳（目標已存在時加 --force）",
        "まだ完了した範囲がありません —— 最初から転送し直してください（転送先が既にあれば --force を付ける）",
        "아직 완료된 구간이 없습니다 —— 처음부터 다시 전송하세요(대상이 이미 있으면 --force 추가)"),
    "续传状态在 {path}，加 --resume 接着传（别去动 {target}）": (
        "Resume state is in {path}; add --resume to continue (don't touch {target})",
        "續傳狀態在 {path}，加 --resume 接著傳（別去動 {target}）",
        "再開状態は {path} にあります。--resume を付けて続きから転送してください（{target} には触れないこと）",
        "이어받기 상태는 {path}에 있습니다. --resume을 붙여 이어서 전송하세요({target}은(는) 건드리지 마세요)"),
    "没有续传状态文件 {path} —— 上一趟没留下可续的记录，去掉 --resume 整份重传": (
        "No resume-state file {path} — the previous run left nothing to resume; drop --resume and transfer in full",
        "沒有續傳狀態檔 {path} —— 上一趟沒留下可續傳的記錄，去掉 --resume 整份重傳",
        "再開状態ファイル {path} がありません —— 前回の転送は再開できる記録を残していません。--resume を外して最初から転送してください",
        "이어받기 상태 파일 {path}이(가) 없습니다 —— 지난번 전송이 이어받을 기록을 남기지 않았으니 --resume을 빼고 처음부터 전송하세요"),
    "续传状态文件 {path} 记的是 {saved_direction} {saved_remote}，与这次的 {direction} {remote} 不是一回事 —— 删掉它，或换一个本地路径": (
        "Resume-state file {path} records {saved_direction} {saved_remote}, which isn't this {direction} {remote} — delete it or use a different local path",
        "續傳狀態檔 {path} 記錄的是 {saved_direction} {saved_remote}，與這次的 {direction} {remote} 不是同一回事 —— 刪除它，或換一個本機路徑",
        "再開状態ファイル {path} に記録されているのは {saved_direction} {saved_remote} で、今回の {direction} {remote} とは別物です —— 削除するか、別のローカルパスを使ってください",
        "이어받기 상태 파일 {path}에 기록된 것은 {saved_direction} {saved_remote}(으)로, 이번의 {direction} {remote}와(과) 다릅니다 —— 지우거나 다른 로컬 경로를 쓰세요"),
    "续传状态文件 {path} 记的文件已经变了（记的 {saved!r}，现在 {current!r}）—— 接着传会拼出一个错的文件。删掉它再整份重传": (
        "The file recorded in resume-state file {path} has changed (recorded {saved!r}, now {current!r}) — resuming would assemble a corrupt file. Delete it and transfer again in full",
        "續傳狀態檔 {path} 記錄的檔案已經變了（記錄的是 {saved!r}，現在是 {current!r}）—— 接著傳會拼出一個錯誤的檔案。刪除它再整份重傳",
        "再開状態ファイル {path} に記録されたファイルが変更されています（記録 {saved!r}、現在 {current!r}）—— 続きから転送すると壊れたファイルになります。削除して最初から転送し直してください",
        "이어받기 상태 파일 {path}에 기록된 파일이 바뀌었습니다(기록 {saved!r}, 현재 {current!r}) —— 이어서 전송하면 잘못된 파일이 됩니다. 지우고 처음부터 다시 전송하세요"),
    "那台 Mac 算 sha256 没成（{code}：{message}），跳过校验": (
        "That Mac couldn't compute sha256 ({code}: {message}); skipping verification",
        "那台 Mac 計算 sha256 沒成功（{code}：{message}），略過驗證",
        "相手の Mac で sha256 を計算できませんでした（{code}：{message}）。検証をスキップします",
        "그 Mac에서 sha256 계산에 실패했습니다({code}: {message}). 검증을 건너뜁니다"),
    "远端算 sha256 没跑成（{code}：{message}），跳过校验": (
        "Couldn't compute sha256 on the remote ({code}: {message}); skipping verification",
        "遠端計算 sha256 沒成功（{code}：{message}），略過驗證",
        "リモートで sha256 を計算できませんでした（{code}：{message}）。検証をスキップします",
        "원격에서 sha256 계산에 실패했습니다({code}: {message}). 검증을 건너뜁니다"),
    "远端既没有 sha256sum 也没有 shasum，跳过校验": (
        "The remote has neither sha256sum nor shasum; skipping verification",
        "遠端既沒有 sha256sum 也沒有 shasum，略過驗證",
        "リモートには sha256sum も shasum もありません。検証をスキップします",
        "원격에 sha256sum도 shasum도 없습니다. 검증을 건너뜁니다"),
    "已用 --no-verify 关掉校验": (
        "Verification turned off with --no-verify",
        "已用 --no-verify 關閉驗證",
        "--no-verify で検証をオフにしました",
        "--no-verify로 검증을 껐습니다"),
    "小于 {size}，默认不做 sha256 校验": (
        "Smaller than {size}; not verified with sha256 by default",
        "小於 {size}，預設不做 sha256 驗證",
        "{size} 未満のため、既定では sha256 を検証しません",
        "{size}보다 작아 기본으로 sha256 검증을 하지 않습니다"),
    "sha256 不一致：本地 {local}，远端 {remote}": (
        "sha256 mismatch: local {local}, remote {remote}",
        "sha256 不一致：本機 {local}，遠端 {remote}",
        "sha256 が一致しません：ローカル {local}、リモート {remote}",
        "sha256 불일치: 로컬 {local}, 원격 {remote}"),
    "传输失败": (
        "Transfer failed",
        "傳輸失敗",
        "転送に失敗しました",
        "전송 실패"),
    "本地文件不存在：{path}": (
        "Local file doesn't exist: {path}",
        "本機檔案不存在：{path}",
        "ローカルファイルがありません：{path}",
        "로컬 파일이 없습니다: {path}"),
    "续传状态文件 {path} 说这份文件已经传完了 —— 要重传就删掉它，或去掉 --resume 加 --force": (
        "Resume-state file {path} says this file has already been fully uploaded — to upload again, delete it, or drop --resume and add --force",
        "續傳狀態檔 {path} 說這份檔案已經傳完了 —— 要重傳就刪除它，或去掉 --resume 加 --force",
        "再開状態ファイル {path} によると、このファイルは転送済みです —— 再転送するにはファイルを削除するか、--resume を外して --force を付けてください",
        "이어받기 상태 파일 {path}에 따르면 이 파일은 이미 다 전송되었습니다 —— 다시 전송하려면 그 파일을 지우거나 --resume을 빼고 --force를 붙이세요"),
    "上传失败（local_read_failed）：{error}": (
        "Upload failed (local_read_failed): {error}",
        "上傳失敗（local_read_failed）：{error}",
        "アップロードに失敗しました（local_read_failed）：{error}",
        "업로드 실패(local_read_failed): {error}"),
    "{path}：{error}": (
        "{path}: {error}",
        "{path}：{error}",
        "{path}：{error}",
        "{path}: {error}"),
    "上传失败（file_exists）：远端已存在 {path}，要覆盖请加 --force": (
        "Upload failed (file_exists): {path} already exists on the remote; add --force to overwrite",
        "上傳失敗（file_exists）：遠端已存在 {path}，要覆寫請加 --force",
        "アップロードに失敗しました（file_exists）：リモートに {path} が既にあります。上書きするには --force を付けてください",
        "업로드 실패(file_exists): 원격에 {path}이(가) 이미 있습니다. 덮어쓰려면 --force를 붙이세요"),
    "上传失败（{code}）：已传 {moved} / {total}。{incomplete}{hint}": (
        "Upload failed ({code}): sent {moved} / {total}. {incomplete}{hint}",
        "上傳失敗（{code}）：已傳 {moved} / {total}。{incomplete}{hint}",
        "アップロードに失敗しました（{code}）：{moved} / {total} 転送済み。{incomplete}{hint}",
        "업로드 실패({code}): {moved} / {total} 전송됨. {incomplete}{hint}"),
    "远端 {path} 现在是**不完整**的文件；": (
        "The remote {path} is now an **incomplete** file. ",
        "遠端 {path} 現在是**不完整**的檔案；",
        "リモートの {path} は現在**不完全な**ファイルです。",
        "원격 {path}은(는) 현재 **불완전한** 파일입니다. "),
    "上传": (
        "Upload",
        "上傳",
        "アップロード",
        "업로드"),
    "本地目录不存在：{path}": (
        "Local directory doesn't exist: {path}",
        "本機目錄不存在：{path}",
        "ローカルのディレクトリがありません：{path}",
        "로컬 디렉터리가 없습니다: {path}"),
    "本地已存在 {path}；要覆盖请加 --force，要接着传请加 --resume": (
        "{path} already exists locally; add --force to overwrite or --resume to continue",
        "本機已存在 {path}；要覆寫請加 --force，要接著傳請加 --resume",
        "ローカルに {path} が既にあります。上書きするには --force、続きから転送するには --resume を付けてください",
        "로컬에 {path}이(가) 이미 있습니다. 덮어쓰려면 --force, 이어서 받으려면 --resume을 붙이세요"),
    "续传状态文件 {path} 在，但半成品 {part} 不见了 —— 删掉状态文件重新下载": (
        "Resume-state file {path} exists but the partial file {part} is gone — delete the state file and download again",
        "續傳狀態檔 {path} 還在，但半成品 {part} 不見了 —— 刪除狀態檔重新下載",
        "再開状態ファイル {path} はありますが、途中までのファイル {part} が見つかりません —— 状態ファイルを削除してダウンロードし直してください",
        "이어받기 상태 파일 {path}은(는) 있지만 받다 만 파일 {part}이(가) 없습니다 —— 상태 파일을 지우고 다시 다운로드하세요"),
    "续传状态文件 {path} 说这份文件已经下完了 —— 要重下就删掉它，或去掉 --resume 加 --force": (
        "Resume-state file {path} says this file has already been fully downloaded — to download again, delete it, or drop --resume and add --force",
        "續傳狀態檔 {path} 說這份檔案已經下載完了 —— 要重新下載就刪除它，或去掉 --resume 加 --force",
        "再開状態ファイル {path} によると、このファイルはダウンロード済みです —— ダウンロードし直すにはファイルを削除するか、--resume を外して --force を付けてください",
        "이어받기 상태 파일 {path}에 따르면 이 파일은 이미 다 다운로드되었습니다 —— 다시 받으려면 그 파일을 지우거나 --resume을 빼고 --force를 붙이세요"),
    "下载失败（local_write_failed）：{error}": (
        "Download failed (local_write_failed): {error}",
        "下載失敗（local_write_failed）：{error}",
        "ダウンロードに失敗しました（local_write_failed）：{error}",
        "다운로드 실패(local_write_failed): {error}"),
    "下载失败（{code}）：已收 {moved} / {total}。半成品在 {part}（目标 {target} 还没生成，内容**不完整**）；{hint}": (
        "Download failed ({code}): received {moved} / {total}. The partial file is {part} ({target} hasn't been created; contents are **incomplete**). {hint}",
        "下載失敗（{code}）：已收 {moved} / {total}。半成品在 {part}（目標 {target} 還沒產生，內容**不完整**）；{hint}",
        "ダウンロードに失敗しました（{code}）：{moved} / {total} 受信済み。途中までのファイルは {part} です（{target} はまだ作成されておらず、内容は**不完全**）。{hint}",
        "다운로드 실패({code}): {moved} / {total} 받음. 받다 만 파일은 {part}입니다({target}은(는) 아직 만들어지지 않았고 내용이 **불완전**함). {hint}"),
    "把 {part} 改名成 {target} 失败：{error}": (
        "Couldn't rename {part} to {target}: {error}",
        "把 {part} 重新命名為 {target} 失敗：{error}",
        "{part} を {target} に名前変更できませんでした：{error}",
        "{part}을(를) {target}(으)로 이름 변경하지 못했습니다: {error}"),
    "下载": (
        "Download",
        "下載",
        "ダウンロード",
        "다운로드"),
    "{verb}完成：{moved} → {target}，{total}，{parallel} 路，{seconds}s，{speed} MiB/s": (
        "{verb} complete: {moved} → {target}, {total}, {parallel} channels, {seconds}s, {speed} MiB/s",
        "{verb}完成：{moved} → {target}，{total}，{parallel} 路，{seconds}s，{speed} MiB/s",
        "{verb}完了：{moved} → {target}、{total}、{parallel} チャネル、{seconds}s、{speed} MiB/s",
        "{verb} 완료: {moved} → {target}, {total}, {parallel}개 채널, {seconds}s, {speed} MiB/s"),
    "（从 {size} 续传）": (
        " (resumed from {size})",
        "（從 {size} 續傳）",
        "（{size} から再開）",
        "({size}부터 이어받음)"),
    "半成品留在 {part}（目标名没生成）": (
        "the partial file is left at {part} (the destination name wasn't created)",
        "半成品留在 {part}（目標名稱沒產生）",
        "途中までのファイルは {part} に残っています（転送先の名前では作成していません）",
        "받다 만 파일은 {part}에 남아 있습니다(대상 이름으로는 만들지 않음)"),
    "远端是完整大小但内容不对": (
        "the remote file is full size but its contents are wrong",
        "遠端是完整大小但內容不對",
        "リモートのファイルはサイズは揃っていますが内容が違います",
        "원격 파일은 크기는 맞지만 내용이 틀립니다"),
    "sha256 不一致": (
        "sha256 mismatch",
        "sha256 不一致",
        "sha256 が一致しません",
        "sha256 불일치"),
    " —— {where}；续传状态已清掉，整份重传（去掉 --resume，目标已存在时加 --force）": (
        " — {where}; resume state has been cleared, transfer again in full (drop --resume, and add --force if the destination exists)",
        " —— {where}；續傳狀態已清除，整份重傳（去掉 --resume，目標已存在時加 --force）",
        " —— {where}。再開状態は消去しました。最初から転送し直してください（--resume を外し、転送先が既にあれば --force を付ける）",
        " —— {where}. 이어받기 상태는 지웠으니 처음부터 다시 전송하세요(--resume을 빼고, 대상이 이미 있으면 --force 추가)"),
    "，sha256 已校验": (
        ", sha256 verified",
        "，sha256 已驗證",
        "、sha256 検証済み",
        ", sha256 검증됨"),
    "，未校验：{note}": (
        ", not verified: {note}",
        "，未驗證：{note}",
        "、未検証：{note}",
        ", 검증 안 함: {note}"),
    "--text 与 --file 只能给一个": (
        "Give either --text or --file, not both",
        "--text 與 --file 只能給一個",
        "--text と --file は、どちらか一方だけを指定してください",
        "--text와 --file 중 하나만 주세요"),
    "读不了 {path}：{error}": (
        "Can't read {path}: {error}",
        "讀不了 {path}：{error}",
        "{path} を読み込めません：{error}",
        "{path}을(를) 읽을 수 없습니다: {error}"),
    "缺少要写的内容：用 --text、--file，或从标准输入给": (
        "Missing content to write: use --text, --file, or standard input",
        "缺少要寫入的內容：用 --text、--file，或從標準輸入給",
        "書き込む内容がありません：--text、--file、または標準入力で渡してください",
        "쓸 내용이 없습니다: --text, --file 또는 표준 입력으로 주세요"),
    "缺少补丁：用 --text、--file，或从标准输入给": (
        "Missing patch: use --text, --file, or standard input",
        "缺少修補檔：用 --text、--file，或從標準輸入給",
        "パッチがありません：--text、--file、または標準入力で渡してください",
        "패치가 없습니다: --text, --file 또는 표준 입력으로 주세요"),
    "内容不是 UTF-8 文本：二进制文件用 `mac put`": (
        "Content isn't UTF-8 text: use `mac put` for binary files",
        "內容不是 UTF-8 文字：二進位檔案用 `mac put`",
        "内容が UTF-8 テキストではありません：バイナリファイルは `mac put` を使ってください",
        "내용이 UTF-8 텍스트가 아닙니다: 바이너리 파일은 `mac put`을 쓰세요"),
    "内容超过 {size}：先写到本地文件，再用 `mac put` 传": (
        "Content exceeds {size}: write it to a local file first, then send it with `mac put`",
        "內容超過 {size}：先寫到本機檔案，再用 `mac put` 傳",
        "内容が {size} を超えています：ローカルファイルに書き出してから `mac put` で転送してください",
        "내용이 {size}을(를) 넘습니다: 먼저 로컬 파일에 쓴 다음 `mac put`으로 보내세요"),
    "--lines / --head / --tail / --offset 只能给一种": (
        "Give only one of --lines / --head / --tail / --offset",
        "--lines / --head / --tail / --offset 只能給一種",
        "--lines / --head / --tail / --offset は 1 つだけ指定してください",
        "--lines / --head / --tail / --offset 중 하나만 주세요"),
    "--lines 要写成 A:B（如 120:180），实得 {value}": (
        "Write --lines as A:B (e.g. 120:180), got {value}",
        "--lines 要寫成 A:B（如 120:180），實際為 {value}",
        "--lines は A:B の形式で指定してください（例：120:180）。指定値 {value}",
        "--lines는 A:B 형식으로 쓰세요(예: 120:180). 받은 값 {value}"),
    "xattr {action} 要给属性名": (
        "xattr {action} needs an attribute name",
        "xattr {action} 要給屬性名稱",
        "xattr {action} には属性名が必要です",
        "xattr {action}에는 속성 이름이 필요합니다"),
    "xattr set 要给值": (
        "xattr set needs a value",
        "xattr set 要給值",
        "xattr set には値が必要です",
        "xattr set에는 값이 필요합니다"),
    "本地这边没法传（已存在且没给 --force，或读写不了）": (
        "Can't transfer on the local side (already exists without --force, or can't read/write)",
        "本機這邊沒辦法傳（已存在且沒給 --force，或無法讀寫）",
        "ローカル側で転送できません（既に存在していて --force がない、または読み書きできない）",
        "로컬 쪽에서 전송할 수 없습니다(이미 있는데 --force가 없거나 읽기·쓰기 불가)"),
    "；{count} 个没成，见 failed": (
        "; {count} failed, see failed",
        "；{count} 個沒成功，見 failed",
        "。{count} 件が失敗、failed を参照",
        "; {count}개 실패, failed 참고"),
    "{verb}：{message}": (
        "{verb}: {message}",
        "{verb}：{message}",
        "{verb}：{message}",
        "{verb}: {message}"),
    "整个目录不用 --resume：重跑一遍（加 --force）或用 `mac sync`，已经一样的文件不会重传": (
        "Whole directories don't use --resume: run it again (with --force) or use `mac sync`; identical files aren't sent again",
        "整個目錄不用 --resume：重跑一次（加 --force）或用 `mac sync`，已經一樣的檔案不會重傳",
        "ディレクトリ全体には --resume を使いません：もう一度実行する（--force を付ける）か `mac sync` を使ってください。同じファイルは再転送されません",
        "디렉터리 전체에는 --resume을 쓰지 않습니다: 다시 실행하거나(--force 추가) `mac sync`를 쓰세요. 이미 같은 파일은 다시 보내지 않습니다"),
    "本地 {path} 不是目录": (
        "Local {path} isn't a directory",
        "本機 {path} 不是目錄",
        "ローカルの {path} はディレクトリではありません",
        "로컬 {path}은(는) 디렉터리가 아닙니다"),
    "{files} 个文件，{size}，{directories} 个目录，{seconds}s": (
        "{files} files, {size}, {directories} directories, {seconds}s",
        "{files} 個檔案，{size}，{directories} 個目錄，{seconds}s",
        "ファイル {files} 件、{size}、ディレクトリ {directories} 件、{seconds}s",
        "파일 {files}개, {size}, 디렉터리 {directories}개, {seconds}s"),
    "；跳过 {count} 个符号链接": (
        "; skipped {count} symbolic links",
        "；略過 {count} 個符號連結",
        "。シンボリックリンク {count} 件をスキップ",
        "; 심볼릭 링크 {count}개 건너뜀"),
    "上传完成": (
        "Upload complete",
        "上傳完成",
        "アップロード完了",
        "업로드 완료"),
    "下载完成": (
        "Download complete",
        "下載完成",
        "ダウンロード完了",
        "다운로드 완료"),
    "要传 {changed} 个文件，{unchanged} 个不用动": (
        "Would transfer {changed} files, {unchanged} unchanged",
        "要傳 {changed} 個檔案，{unchanged} 個不用動",
        "転送するファイル {changed} 件、変更不要 {unchanged} 件",
        "전송할 파일 {changed}개, 그대로 둘 파일 {unchanged}개"),
    "，要删 {count} 个": (
        ", would delete {count}",
        "，要刪除 {count} 個",
        "、削除 {count} 件",
        ", 삭제할 파일 {count}개"),
    "（--dry-run，没有动文件）": (
        " (--dry-run, no files changed)",
        "（--dry-run，沒有動檔案）",
        "（--dry-run のため、ファイルは変更していません）",
        "(--dry-run, 파일은 건드리지 않음)"),
    "传了 {files} 个文件（{size}），{unchanged} 个没变": (
        "Transferred {files} files ({size}), {unchanged} unchanged",
        "傳了 {files} 個檔案（{size}），{unchanged} 個沒變",
        "ファイル {files} 件を転送（{size}）、変更なし {unchanged} 件",
        "파일 {files}개 전송({size}), 변경 없음 {unchanged}개"),
    "，删了 {count} 个（在那台 Mac 的废纸篓里）": (
        ", deleted {count} (in that Mac's Trash)",
        "，刪除了 {count} 個（在那台 Mac 的垃圾桶裡）",
        "、{count} 件を削除（相手の Mac のゴミ箱内）",
        ", {count}개 삭제(그 Mac의 휴지통에 있음)"),
    "，删了 {count} 个": (
        ", deleted {count}",
        "，刪除了 {count} 個",
        "、{count} 件を削除",
        ", {count}개 삭제"),
    "同步完成：{message}": (
        "Sync complete: {message}",
        "同步完成：{message}",
        "同期完了：{message}",
        "동기화 완료: {message}"),
    "没有配对过的 Mac": (
        "No paired Macs",
        "沒有配對過的 Mac",
        "ペアリング済みの Mac はありません",
        "페어링된 Mac이 없습니다"),
    "只读": (
        "read-only",
        "唯讀",
        "読み出し専用",
        "읽기 전용"),
    "读写": (
        "read-write",
        "讀寫",
        "読み書き",
        "읽기·쓰기"),
    "-- {path} 不是 UTF-8 文本（{bytes} 字节）：用 `mac get` 下载后本地处理": (
        "-- {path} isn't UTF-8 text ({bytes} bytes): download it with `mac get` and handle it locally",
        "-- {path} 不是 UTF-8 文字（{bytes} 位元組）：用 `mac get` 下載後在本機處理",
        "-- {path} は UTF-8 テキストではありません（{bytes} バイト）：`mac get` でダウンロードしてローカルで処理してください",
        "-- {path}은(는) UTF-8 텍스트가 아닙니다({bytes}바이트): `mac get`으로 다운로드해 로컬에서 처리하세요"),
    "（没有扩展属性）": (
        "(no extended attributes)",
        "（沒有延伸屬性）",
        "（拡張属性はありません）",
        "(확장 속성 없음)"),
    "值": (
        "Value",
        "值",
        "値",
        "값"),
    "字段": (
        "Field",
        "欄位",
        "フィールド",
        "필드"),
    "否": (
        "no",
        "否",
        "いいえ",
        "아니요"),
    "是": (
        "yes",
        "是",
        "はい",
        "예"),
    "-- 输出已截断（--max-lines / --max-bytes 可放宽）": (
        "-- Output truncated (raise --max-lines / --max-bytes)",
        "-- 輸出已截斷（--max-lines / --max-bytes 可放寬）",
        "-- 出力を切り詰めました（--max-lines / --max-bytes で緩和できます）",
        "-- 출력이 잘렸습니다(--max-lines / --max-bytes로 늘릴 수 있음)"),
    "-- 已超时；**命令可能还在远端继续跑**": (
        "-- Timed out; **the command may still be running on the remote**",
        "-- 已逾時；**指令可能還在遠端繼續執行**",
        "-- タイムアウトしました。**コマンドはリモートでまだ実行中の可能性があります**",
        "-- 시간 초과. **명령이 원격에서 아직 실행 중일 수 있습니다**"),
    "-- 输出太长，只给了最后一段": (
        "-- Output too long; only the last part is shown",
        "-- 輸出太長，只給了最後一段",
        "-- 出力が長すぎるため、最後の部分だけを表示しています",
        "-- 출력이 너무 길어 마지막 부분만 표시합니다"),
    "\n-- 内容不完整：读取期间远端文件变大了": (
        "\n-- Content incomplete: the remote file grew while it was being read",
        "\n-- 內容不完整：讀取期間遠端檔案變大了",
        "\n-- 内容が不完全です：読み取り中にリモートのファイルが大きくなりました",
        "\n-- 내용이 불완전합니다: 읽는 동안 원격 파일이 커졌습니다"),
    "-- {path} 不是 UTF-8 文本（{bytes} 字节）：用 `sftp get` 下载后本地处理": (
        "-- {path} isn't UTF-8 text ({bytes} bytes): download it with `sftp get` and handle it locally",
        "-- {path} 不是 UTF-8 文字（{bytes} 位元組）：用 `sftp get` 下載後在本機處理",
        "-- {path} は UTF-8 テキストではありません（{bytes} バイト）：`sftp get` でダウンロードしてローカルで処理してください",
        "-- {path}은(는) UTF-8 텍스트가 아닙니다({bytes}바이트): `sftp get`으로 다운로드해 로컬에서 처리하세요"),
    "\n-- 读屏已截断": (
        "\n-- Screen read truncated",
        "\n-- 讀取畫面已截斷",
        "\n-- 画面の読み取りを切り詰めました",
        "\n-- 화면 읽기가 잘렸습니다"),
    "截一张图（第一次用要在 uTerm 里点「允许」）": (
        "Take a screenshot (the first time, someone has to click “Allow” in uTerm)",
        "擷取一張畫面（第一次使用要在 uTerm 裡點「允許」）",
        "スクリーンショットを撮ります（初回は uTerm で「許可」をクリックする必要があります）",
        "스크린샷을 찍습니다(처음에는 uTerm에서 '허용'을 클릭해야 합니다)"),
    "列出那台 Mac 上的窗口（id、App、标题、大小）": (
        "List the windows on that Mac (id, app, title, size)",
        "列出那台 Mac 上的視窗（id、App、標題、大小）",
        "その Mac のウインドウを一覧表示します（id、App、タイトル、サイズ）",
        "그 Mac의 윈도우를 나열합니다(id, 앱, 제목, 크기)"),
    "鼠标指针在哪": (
        "Where the mouse pointer is",
        "滑鼠指標在哪裡",
        "マウスポインタの位置",
        "마우스 포인터 위치"),
    "点一下": (
        "Click",
        "點一下",
        "クリックします",
        "클릭합니다"),
    "把鼠标挪过去": (
        "Move the mouse there",
        "把滑鼠移過去",
        "マウスをそこへ移動します",
        "마우스를 그곳으로 옮깁니다"),
    "按住拖过一串点：X1 Y1 X2 Y2 [X3 Y3 …]": (
        "Drag through a series of points: X1 Y1 X2 Y2 [X3 Y3 …]",
        "按住拖過一串點：X1 Y1 X2 Y2 [X3 Y3 …]",
        "一連の点をドラッグします：X1 Y1 X2 Y2 [X3 Y3 …]",
        "여러 점을 따라 드래그합니다: X1 Y1 X2 Y2 [X3 Y3 …]"),
    "在某处滚动": (
        "Scroll at a point",
        "在某處捲動",
        "指定した位置でスクロールします",
        "지정한 위치에서 스크롤합니다"),
    "按键或组合键：return、cmd+shift+t、ctrl+c": (
        "Press a key or combination: return, cmd+shift+t, ctrl+c",
        "按鍵或組合鍵：return、cmd+shift+t、ctrl+c",
        "キーまたは組み合わせを押します：return、cmd+shift+t、ctrl+c",
        "키나 조합 키를 누릅니다: return, cmd+shift+t, ctrl+c"),
    "输入一段文字（来自参数或 --stdin）": (
        "Type some text (from the argument or --stdin)",
        "輸入一段文字（來自參數或 --stdin）",
        "テキストを入力します（引数または --stdin から）",
        "텍스트를 입력합니다(인수 또는 --stdin에서)"),
    "把一个窗口切到最前面": (
        "Bring a window to the front",
        "把一個視窗切到最前面",
        "ウインドウを最前面に表示します",
        "윈도우를 맨 앞으로 가져옵니다"),
    "等一会儿（毫秒），可以顺带截图": (
        "Wait a while (milliseconds), optionally taking a screenshot after",
        "等一會兒（毫秒），可以順便擷取畫面",
        "しばらく待ちます（ミリ秒）。続けてスクリーンショットも撮れます",
        "잠시 기다립니다(밀리초). 이어서 스크린샷도 찍을 수 있습니다"),
    "放掉到那台 Mac 的连接，并结束程序操作屏幕的授权": (
        "Release the connection to that Mac and end the permission to operate its screen",
        "放掉到那台 Mac 的連線，並結束程式操作螢幕的授權",
        "その Mac への接続を解放し、画面操作の許可を終了します",
        "그 Mac과의 연결을 해제하고 화면 조작 권한을 종료합니다"),
    "只截这一块放大看（最近一次整屏截图的像素）；坐标基准不变": (
        "Capture only this area to zoom in (pixels of the latest full screenshot); the coordinate basis stays the same",
        "只擷取這一塊放大看（最近一次整個畫面截圖的像素）；座標基準不變",
        "この範囲だけを拡大して撮ります（直近の全画面スクリーンショットのピクセル）。座標の基準は変わりません",
        "이 영역만 확대해 찍습니다(가장 최근 전체 화면 스크린샷의 픽셀). 좌표 기준은 바뀌지 않습니다"),
    "--region 用 0 到 1 的比例": (
        "--region uses fractions from 0 to 1",
        "--region 用 0 到 1 的比例",
        "--region を 0〜1 の割合で指定します",
        "--region을 0~1 비율로 지정합니다"),
    "双击": (
        "Double-click",
        "按兩下",
        "ダブルクリック",
        "더블 클릭"),
    "三击": (
        "Triple-click",
        "按三下",
        "トリプルクリック",
        "세 번 클릭"),
    "按下鼠标键（不松开）": (
        "Press the mouse button (without releasing)",
        "按下滑鼠按鍵（不放開）",
        "マウスボタンを押します（離しません）",
        "마우스 버튼을 누릅니다(떼지 않음)"),
    "松开鼠标键": (
        "Release the mouse button",
        "放開滑鼠按鍵",
        "マウスボタンを離します",
        "마우스 버튼을 뗍니다"),
    "拖多久（毫秒），默认 300": (
        "How long to drag (milliseconds), default 300",
        "拖多久（毫秒），預設 300",
        "ドラッグにかける時間（ミリ秒）。デフォルトは 300",
        "드래그 시간(밀리초), 기본값 300"),
    "滚几格，默认 3": (
        "How many notches to scroll, default 3",
        "捲動幾格，預設 3",
        "スクロールする量（目盛り数）。デフォルトは 3",
        "스크롤할 칸 수, 기본값 3"),
    "按点滚，不按格": (
        "Scroll by points instead of notches",
        "按點捲動，不按格",
        "目盛りではなくポイント単位でスクロールします",
        "칸이 아니라 포인트 단위로 스크롤합니다"),
    "连按几次": (
        "How many times to press",
        "連按幾次",
        "押す回数",
        "누를 횟수"),
    "按住多久（毫秒）": (
        "How long to hold (milliseconds)",
        "按住多久（毫秒）",
        "押し続ける時間（ミリ秒）",
        "누르고 있을 시간(밀리초)"),
    "从标准输入读要输入的文字": (
        "Read the text to type from standard input",
        "從標準輸入讀要輸入的文字",
        "入力するテキストを標準入力から読みます",
        "입력할 텍스트를 표준 입력에서 읽습니다"),
    "-- 那台 Mac 前面有人在操作": (
        "-- Someone is using that Mac",
        "-- 那台 Mac 前面有人在操作",
        "-- その Mac を誰かが操作しています",
        "-- 누군가 그 Mac을 조작하고 있습니다"),
    "-- 那台 Mac 停在锁屏界面上": (
        "-- That Mac is on the lock screen",
        "-- 那台 Mac 停在鎖定畫面上",
        "-- その Mac はロック画面になっています",
        "-- 그 Mac은 잠금 화면에 있습니다"),
    "只操作这个窗口（`mac windows` 列出的 id）；不写是整块显示器": (
        "Operate only this window (an id listed by `mac windows`); omit for the whole display",
        "只操作這個視窗（`mac windows` 列出的 id）；不寫是整個顯示器",
        "このウインドウだけを操作します（`mac windows` で一覧表示される id）。省略するとディスプレイ全体",
        "이 윈도우만 조작합니다(`mac windows`가 나열하는 id). 생략하면 디스플레이 전체"),
    "哪块显示器；不写是主显示器": (
        "Which display; omit for the main display",
        "哪個顯示器；不寫是主顯示器",
        "どのディスプレイか。省略するとメインディスプレイ",
        "어느 디스플레이인지. 생략하면 주 디스플레이"),
    "授权面板上显示的程序自称（只作参考）；缺省取环境变量 UTERM_AGENT_NAME": (
        "The program name shown on the permission panel (for reference only); defaults to the UTERM_AGENT_NAME environment variable",
        "授權面板上顯示的程式自稱（僅供參考）；預設取環境變數 UTERM_AGENT_NAME",
        "許可パネルに表示するプログラムの自称（参考用）。デフォルトは環境変数 UTERM_AGENT_NAME",
        "권한 패널에 표시할 프로그램의 자칭 이름(참고용). 기본값은 환경 변수 UTERM_AGENT_NAME"),
    "横坐标（最近一次截图的像素）": (
        "X coordinate (pixels of the latest screenshot)",
        "橫座標（最近一次截圖的像素）",
        "X 座標（直近のスクリーンショットのピクセル）",
        "X 좌표(가장 최근 스크린샷의 픽셀)"),
    "纵坐标（最近一次截图的像素）": (
        "Y coordinate (pixels of the latest screenshot)",
        "縱座標（最近一次截圖的像素）",
        "Y 座標（直近のスクリーンショットのピクセル）",
        "Y 좌표(가장 최근 스크린샷의 픽셀)"),
    "用右键": (
        "Use the right button",
        "用右鍵",
        "右ボタンを使います",
        "오른쪽 버튼을 사용합니다"),
    "用中键": (
        "Use the middle button",
        "用中鍵",
        "中ボタンを使います",
        "가운데 버튼을 사용합니다"),
    "同时按住的修饰键，逗号分隔：cmd,shift,option,control,fn": (
        "Modifier keys to hold, comma-separated: cmd,shift,option,control,fn",
        "同時按住的輔助鍵，逗號分隔：cmd,shift,option,control,fn",
        "同時に押す修飾キー（カンマ区切り）：cmd,shift,option,control,fn",
        "함께 누를 보조 키(쉼표로 구분): cmd,shift,option,control,fn"),
    "drag 要成对给坐标，至少起点和终点两个点：X1 Y1 X2 Y2 [X3 Y3 …]": (
        "drag needs coordinates in pairs, at least a start and an end point: X1 Y1 X2 Y2 [X3 Y3 …]",
        "drag 要成對給座標，至少起點和終點兩個點：X1 Y1 X2 Y2 [X3 Y3 …]",
        "drag には座標を対で、少なくとも始点と終点の 2 点を指定してください：X1 Y1 X2 Y2 [X3 Y3 …]",
        "drag에는 좌표를 쌍으로, 최소한 시작점과 끝점 두 개를 주세요: X1 Y1 X2 Y2 [X3 Y3 …]"),
    "坐标是 0 到 1 的比例，不是截图像素": (
        "Coordinates are fractions from 0 to 1, not screenshot pixels",
        "座標是 0 到 1 的比例，不是截圖像素",
        "座標は 0〜1 の割合で、スクリーンショットのピクセルではありません",
        "좌표는 0~1 비율이며 스크린샷 픽셀이 아닙니다"),
    "做完顺带截一张图": (
        "Take a screenshot when done",
        "做完順便擷取一張畫面",
        "終わったらスクリーンショットも撮ります",
        "끝나면 스크린샷도 찍습니다"),
    "做完等多久再回（毫秒），默认 250": (
        "How long to wait before replying (milliseconds), default 250",
        "做完等多久再回（毫秒），預設 250",
        "終わってから返答までの待ち時間（ミリ秒）。デフォルトは 250",
        "끝난 뒤 응답 전에 기다릴 시간(밀리초), 기본값 250"),
    "截图写到这里；缺省写进临时目录的 uterm-screens/": (
        "Write the screenshot here; defaults to uterm-screens/ in the temporary directory",
        "截圖寫到這裡；預設寫進暫存目錄的 uterm-screens/",
        "スクリーンショットの保存先。デフォルトは一時ディレクトリの uterm-screens/",
        "스크린샷을 저장할 곳. 기본값은 임시 디렉터리의 uterm-screens/"),
    "截图用 JPEG（默认 PNG，太大时自动换 JPEG）": (
        "Use JPEG for screenshots (PNG by default; switches to JPEG automatically when too large)",
        "截圖用 JPEG（預設 PNG，太大時自動換 JPEG）",
        "スクリーンショットを JPEG にします（デフォルトは PNG。大きすぎると自動的に JPEG）",
        "스크린샷을 JPEG로 저장합니다(기본값은 PNG, 너무 크면 자동으로 JPEG)"),
    "截图长边的像素上限，默认 1456": (
        "Maximum pixels on the screenshot's long edge, default 1456",
        "截圖長邊的像素上限，預設 1456",
        "スクリーンショットの長辺のピクセル上限。デフォルトは 1456",
        "스크린샷 긴 변의 픽셀 상한, 기본값 1456"),
    "截图里不画鼠标指针": (
        "Leave the mouse pointer out of the screenshot",
        "截圖裡不畫滑鼠指標",
        "スクリーンショットにマウスポインタを描きません",
        "스크린샷에 마우스 포인터를 그리지 않습니다"),
    "不写文件，把图片原文（base64）放进 JSON": (
        "Don't write a file; put the image data (base64) in the JSON",
        "不寫檔案，把圖片原文（base64）放進 JSON",
        "ファイルに書かず、画像データ（base64）を JSON に入れます",
        "파일로 저장하지 않고 이미지 데이터(base64)를 JSON에 넣습니다"),
    "等待你在这台 Mac 的 uTerm 里点「允许」，让程序操作那台 Mac 的屏幕（90 秒内）…": (
        "Waiting for you to click “Allow” in uTerm on this Mac so the program can operate that Mac's screen (within 90 seconds)…",
        "等待你在這台 Mac 的 uTerm 裡點「允許」，讓程式操作那台 Mac 的螢幕（90 秒內）…",
        "この Mac の uTerm で「許可」をクリックして、プログラムがその Mac の画面を操作できるようにしてください（90 秒以内）…",
        "이 Mac의 uTerm에서 '허용'을 클릭해 프로그램이 그 Mac의 화면을 조작하도록 해 주세요(90초 이내)…"),
    "那台 Mac 屏上有系统授权框：等待你在这台 Mac 的 uTerm 里确认这次操作（90 秒内）…": (
        "There's a system permission prompt on that Mac's screen: waiting for you to confirm this action in uTerm on this Mac (within 90 seconds)…",
        "那台 Mac 螢幕上有系統授權框：等待你在這台 Mac 的 uTerm 裡確認這次操作（90 秒內）…",
        "その Mac の画面にシステムの許可ダイアログがあります。この Mac の uTerm でこの操作を確認してください（90 秒以内）…",
        "그 Mac 화면에 시스템 권한 요청 창이 있습니다. 이 Mac의 uTerm에서 이번 조작을 확인해 주세요(90초 이내)…"),
    "--region 要写成 X,Y,W,H（宽高大于 0），实得 {value}": (
        "--region must be X,Y,W,H (width and height greater than 0); got {value}",
        "--region 要寫成 X,Y,W,H（寬高大於 0），實得 {value}",
        "--region は X,Y,W,H の形で指定してください（幅と高さは 0 より大きく）。指定値：{value}",
        "--region은 X,Y,W,H 형식이어야 합니다(너비와 높이는 0보다 큼). 받은 값: {value}"),
    "截图写不进本地文件：{error}": (
        "Couldn't write the screenshot to a local file: {error}",
        "截圖寫不進本機檔案：{error}",
        "スクリーンショットをローカルファイルに書き込めません：{error}",
        "스크린샷을 로컬 파일에 쓸 수 없습니다: {error}"),
    "要输入的文字和 --stdin 只能给一个": (
        "Give either the text to type or --stdin, not both",
        "要輸入的文字和 --stdin 只能給一個",
        "入力するテキストと --stdin はどちらか一方だけ指定してください",
        "입력할 텍스트와 --stdin 중 하나만 주세요"),
    "要输入的文字是空的": (
        "The text to type is empty",
        "要輸入的文字是空的",
        "入力するテキストが空です",
        "입력할 텍스트가 비어 있습니다"),
    "缺少要输入的文字：写在参数里，或用 --stdin": (
        "Missing the text to type: give it as an argument, or use --stdin",
        "缺少要輸入的文字：寫在參數裡，或用 --stdin",
        "入力するテキストがありません。引数で指定するか、--stdin を使ってください",
        "입력할 텍스트가 없습니다. 인수로 주거나 --stdin을 사용하세요"),
    "标准输入不是 UTF-8 文本": (
        "Standard input isn't UTF-8 text",
        "標準輸入不是 UTF-8 文字",
        "標準入力が UTF-8 テキストではありません",
        "표준 입력이 UTF-8 텍스트가 아닙니다"),
    # 雷电算力底座：workspace / offload / shard-test
    "本机": (
        "This Mac",
        "本機",
        "このMac",
        "이 Mac"),
    "双机分片测试通过：共 {count} 项，总耗时 {wall} ms（远端 {rms} ms ∥ 本机 {lms} ms）": (
        "Sharded tests passed: {count} tests, {wall} ms total (remote {rms} ms ∥ local {lms} ms)",
        "雙機分片測試通過：共 {count} 項，總耗時 {wall} ms（遠端 {rms} ms ∥ 本機 {lms} ms）",
        "分割テストに成功しました：{count} 件、合計 {wall} ms（リモート {rms} ms ∥ ローカル {lms} ms）",
        "분할 테스트 통과: {count}개, 총 {wall} ms(원격 {rms} ms ∥ 로컬 {lms} ms)"),
    "双机分片测试失败：共 {count} 项（失败 {failed}），总耗时 {wall} ms（远端 {rms} ms ∥ 本机 {lms} ms）": (
        "Sharded tests failed: {count} tests ({failed} failed), {wall} ms total (remote {rms} ms ∥ local {lms} ms)",
        "雙機分片測試失敗：共 {count} 項（失敗 {failed}），總耗時 {wall} ms（遠端 {rms} ms ∥ 本機 {lms} ms）",
        "分割テストに失敗しました：{count} 件（失敗 {failed}）、合計 {wall} ms（リモート {rms} ms ∥ ローカル {lms} ms）",
        "분할 테스트 실패: {count}개(실패 {failed}), 총 {wall} ms(원격 {rms} ms ∥ 로컬 {lms} ms)"),
    "登记工作区：对齐两台 Mac 上的路径并做第一次同步": (
        "Register a workspace: align its path on both Macs and run the first sync",
        "登記工作區：對齊兩台 Mac 上的路徑並進行第一次同步",
        "ワークスペースを登録：2 台の Mac でパスをそろえ、最初の同期を行います",
        "작업 공간 등록: 두 Mac의 경로를 맞추고 첫 동기화를 실행합니다"),
    "本地工作区目录（默认当前目录）": (
        "Local workspace directory (default: current directory)",
        "本機工作區目錄（預設為目前目錄）",
        "ローカルのワークスペースディレクトリ（既定は現在のディレクトリ）",
        "로컬 작업 공간 디렉터리(기본값: 현재 디렉터리)"),
    "算力 Mac（缺省自动挑雷电 RDMA 在线的那台）": (
        "Compute Mac (default: the one online over Thunderbolt RDMA)",
        "運算 Mac（預設自動挑選以雷電 RDMA 在線的那台）",
        "コンピュート用 Mac（既定では Thunderbolt RDMA でオンラインの Mac を自動選択）",
        "연산용 Mac(기본값: Thunderbolt RDMA로 온라인인 Mac 자동 선택)"),
    "两台 Mac 共用的规范根目录": (
        "Canonical root directory shared by both Macs",
        "兩台 Mac 共用的規範根目錄",
        "2 台の Mac で共通の正規ルートディレクトリ",
        "두 Mac이 함께 쓰는 표준 루트 디렉터리"),
    "那台 Mac 上的绝对路径；工作区不在 ~/Workspace 下时必须给": (
        "Absolute path on the other Mac; required when the workspace is not under ~/Workspace",
        "那台 Mac 上的絕對路徑；工作區不在 ~/Workspace 下時必須提供",
        "相手の Mac 上の絶対パス。ワークスペースが ~/Workspace の下にない場合は必須",
        "상대 Mac의 절대 경로. 작업 공간이 ~/Workspace 아래에 없으면 필수"),
    "额外排除的通配符，可重复": (
        "Additional glob to exclude; repeatable",
        "額外排除的萬用字元，可重複",
        "追加で除外するワイルドカード（複数指定可）",
        "추가로 제외할 와일드카드, 여러 번 지정 가능"),
    "三向增量同步（两边都改过的文件按 --prefer 保留一边，另一边先备份）": (
        "Three-way incremental sync (files changed on both sides keep the --prefer side; the other is backed up first)",
        "三向增量同步（兩邊都改過的檔案依 --prefer 保留一邊，另一邊先備份）",
        "3 方向の差分同期（両側で変更されたファイルは --prefer の側を残し、もう一方は先にバックアップ）",
        "3방향 증분 동기화(양쪽에서 바뀐 파일은 --prefer 쪽을 남기고 다른 쪽은 먼저 백업)"),
    "算力 Mac": (
        "Compute Mac",
        "運算 Mac",
        "コンピュート用 Mac",
        "연산용 Mac"),
    "同步方向（默认 auto 三向对账）": (
        "Sync direction (default: auto, three-way reconcile)",
        "同步方向（預設 auto 三向對帳）",
        "同期の方向（既定は auto：3 方向の照合）",
        "동기화 방향(기본값 auto: 3방향 대조)"),
    "两边都改过时保留哪一边（另一边先备份到 .uterm/conflicts/）": (
        "Which side to keep when both changed (the other is backed up to .uterm/conflicts/ first)",
        "兩邊都改過時保留哪一邊（另一邊先備份到 .uterm/conflicts/）",
        "両側で変更されたときに残す側（もう一方は先に .uterm/conflicts/ にバックアップ）",
        "양쪽에서 바뀌었을 때 남길 쪽(다른 쪽은 먼저 .uterm/conflicts/에 백업)"),
    "只预览变更与冲突，不落盘": (
        "Only preview changes and conflicts; write nothing",
        "只預覽變更與衝突，不寫入",
        "変更と競合をプレビューするだけで、書き込みません",
        "변경과 충돌만 미리 보고 아무것도 쓰지 않음"),
    "允许一次删掉一大批文件（默认拒绝，防止一边被清空时连累另一边）": (
        "Allow deleting a large batch of files at once (refused by default so an emptied side can't wipe the other)",
        "允許一次刪除一大批檔案（預設拒絕，避免一邊被清空時連累另一邊）",
        "一度に大量のファイルを削除することを許可（既定では拒否。片側が空になったときにもう一方を巻き込まないため）",
        "한 번에 많은 파일 삭제 허용(기본값은 거부. 한쪽이 비워졌을 때 다른 쪽까지 지워지지 않도록)"),
    "常驻监听本地变更并同步，拔线时自动等待": (
        "Keep watching local changes and sync them; wait while unplugged",
        "常駐監看本機變更並同步，拔線時自動等待",
        "ローカルの変更を監視し続けて同期。ケーブルが外れている間は待機",
        "로컬 변경을 계속 감시해 동기화하고, 케이블이 빠져 있으면 기다림"),
    "--watch 轮询间隔秒数（默认 0.2）": (
        "--watch polling interval in seconds (default 0.2)",
        "--watch 輪詢間隔秒數（預設 0.2）",
        "--watch のポーリング間隔（秒、既定 0.2）",
        "--watch 폴링 간격(초, 기본값 0.2)"),
    "查看工作区对应的算力 Mac、雷电 RDMA 速率与待同步的变更": (
        "Show the workspace's compute Mac, Thunderbolt RDMA speed, and pending changes",
        "查看工作區對應的運算 Mac、雷電 RDMA 速率與待同步的變更",
        "ワークスペースのコンピュート用 Mac、Thunderbolt RDMA の速度、未同期の変更を表示",
        "작업 공간의 연산용 Mac, Thunderbolt RDMA 속도, 동기화 대기 중인 변경 표시"),
    "在算力 Mac 上开一个独立的 Git Worktree 给 Agent 用": (
        "Create a separate Git worktree on the compute Mac for an agent",
        "在運算 Mac 上開一個獨立的 Git Worktree 給 Agent 使用",
        "コンピュート用 Mac に Agent 用の独立した Git Worktree を作成",
        "연산용 Mac에 Agent용 독립 Git Worktree 만들기"),
    "本地 Git 仓库路径（默认当前目录）": (
        "Local Git repository path (default: current directory)",
        "本機 Git 儲存庫路徑（預設為目前目錄）",
        "ローカルの Git リポジトリのパス（既定は現在のディレクトリ）",
        "로컬 Git 저장소 경로(기본값: 현재 디렉터리)"),
    "要创建或切换到的分支名": (
        "Branch to create or switch to",
        "要建立或切換到的分支名稱",
        "作成または切り替えるブランチ名",
        "만들거나 전환할 브랜치 이름"),
    "建好 Worktree 后在里面执行的命令": (
        "Command to run inside the worktree once it is created",
        "建立 Worktree 後在其中執行的指令",
        "Worktree の作成後にその中で実行するコマンド",
        "Worktree를 만든 뒤 그 안에서 실행할 명령"),
    "查看、启用或停用对 CLAUDE.md / GEMINI.md / AGENTS.md 的自动维护": (
        "Show, enable, or disable automatic upkeep of CLAUDE.md / GEMINI.md / AGENTS.md",
        "查看、啟用或停用對 CLAUDE.md / GEMINI.md / AGENTS.md 的自動維護",
        "CLAUDE.md / GEMINI.md / AGENTS.md の自動メンテナンスを表示・有効化・無効化",
        "CLAUDE.md / GEMINI.md / AGENTS.md 자동 관리 보기, 켜기 또는 끄기"),
    "查看各工具全局规则文件的受管状态（默认）": (
        "Show the managed state of each tool's global rules file (default)",
        "查看各工具全域規則檔的受管狀態（預設）",
        "各ツールのグローバルルールファイルの管理状態を表示（既定）",
        "각 도구 전역 규칙 파일의 관리 상태 표시(기본값)"),
    "解除退订并立即写入或更新受管段落": (
        "Opt back in and write or update the managed section now",
        "解除退訂並立即寫入或更新受管段落",
        "オプトアウトを解除し、管理セクションをすぐに書き込みまたは更新",
        "자동 관리 해제를 취소하고 관리 섹션을 지금 쓰거나 업데이트"),
    "摘除受管段落并记下退订（之后检测到 RDMA 也不再自动写入）": (
        "Remove the managed section and opt out (no automatic writes even when RDMA is detected later)",
        "移除受管段落並記下退訂（之後偵測到 RDMA 也不再自動寫入）",
        "管理セクションを削除してオプトアウト（今後 RDMA を検出しても自動で書き込みません）",
        "관리 섹션을 제거하고 자동 관리를 해제(이후 RDMA를 감지해도 자동으로 쓰지 않음)"),
    "算力 Mac（缺省优先选雷电 RDMA 在线的那台）": (
        "Compute Mac (default: prefers the one online over Thunderbolt RDMA)",
        "運算 Mac（預設優先選以雷電 RDMA 在線的那台）",
        "コンピュート用 Mac（既定では Thunderbolt RDMA でオンラインの Mac を優先）",
        "연산용 Mac(기본값: Thunderbolt RDMA로 온라인인 Mac 우선)"),
    "项目工作目录（默认当前目录）": (
        "Project working directory (default: current directory)",
        "專案工作目錄（預設為目前目錄）",
        "プロジェクトの作業ディレクトリ（既定は現在のディレクトリ）",
        "프로젝트 작업 디렉터리(기본값: 현재 디렉터리)"),
    "命令成功后拉回本机的相对路径（文件或目录），可重复": (
        "Relative path (file or directory) to bring back to this Mac after the command succeeds; repeatable",
        "指令成功後拉回本機的相對路徑（檔案或目錄），可重複",
        "コマンド成功後にこの Mac へ取り戻す相対パス（ファイルまたはディレクトリ、複数指定可）",
        "명령이 성공한 뒤 이 Mac으로 가져올 상대 경로(파일 또는 디렉터리), 여러 번 지정 가능"),
    "跳过执行前的增量同步": (
        "Skip the incremental sync before running",
        "略過執行前的增量同步",
        "実行前の差分同期をスキップ",
        "실행 전 증분 동기화 건너뛰기"),
    "不注入共享编译缓存的环境变量": (
        "Don't inject the shared compilation cache environment variables",
        "不注入共享編譯快取的環境變數",
        "共有コンパイルキャッシュの環境変数を注入しない",
        "공유 컴파일 캐시 환경 변수를 주입하지 않음"),
    "只有雷电 RDMA 连通时才卸载，否则在本机执行": (
        "Offload only when Thunderbolt RDMA is connected; otherwise run on this Mac",
        "只有雷電 RDMA 連通時才卸載，否則在本機執行",
        "Thunderbolt RDMA が接続されているときだけオフロードし、それ以外はこの Mac で実行",
        "Thunderbolt RDMA가 연결된 경우에만 오프로드하고, 아니면 이 Mac에서 실행"),
    "没有在线的算力 Mac 时直接报错，不在本机执行": (
        "Fail when no compute Mac is online instead of running on this Mac",
        "沒有在線的運算 Mac 時直接報錯，不在本機執行",
        "オンラインのコンピュート用 Mac がないときはエラーにし、この Mac では実行しない",
        "온라인인 연산용 Mac이 없으면 이 Mac에서 실행하지 않고 오류를 반환"),
    "远端静默超时（秒），默认 300": (
        "Remote idle timeout in seconds, default 300",
        "遠端靜默逾時（秒），預設 300",
        "リモートの無出力タイムアウト（秒）、既定 300",
        "원격 무응답 제한 시간(초), 기본값 300"),
    "远端总时长上限（秒），默认 7200": (
        "Remote total duration limit in seconds, default 7200",
        "遠端總時長上限（秒），預設 7200",
        "リモートの合計時間の上限（秒）、既定 7200",
        "원격 총 실행 시간 한도(초), 기본값 7200"),
    "要执行的整串 shell 命令": (
        "Whole shell command to run",
        "要執行的整串 shell 指令",
        "実行するシェルコマンド全体",
        "실행할 셸 명령 전체"),
    "算力 Mac（离线时整套在本机运行）": (
        "Compute Mac (when offline, the whole suite runs on this Mac)",
        "運算 Mac（離線時整套在本機執行）",
        "コンピュート用 Mac（オフライン時はすべてこの Mac で実行）",
        "연산용 Mac(오프라인이면 전체를 이 Mac에서 실행)"),
    "工程根目录（默认当前目录）": (
        "Project root directory (default: current directory)",
        "專案根目錄（預設為目前目錄）",
        "プロジェクトのルートディレクトリ（既定は現在のディレクトリ）",
        "프로젝트 루트 디렉터리(기본값: 현재 디렉터리)"),
    ".xcodeproj 路径（缺省自动探测当前目录）": (
        ".xcodeproj path (default: detected in the current directory)",
        ".xcodeproj 路徑（預設自動偵測目前目錄）",
        ".xcodeproj のパス（既定では現在のディレクトリから自動検出）",
        ".xcodeproj 경로(기본값: 현재 디렉터리에서 자동 감지)"),
    "Xcode Scheme 名（默认 uTerm）": (
        "Xcode scheme name (default uTerm)",
        "Xcode Scheme 名稱（預設 uTerm）",
        "Xcode のスキーム名（既定 uTerm）",
        "Xcode 스킴 이름(기본값 uTerm)"),
    "xcodebuild 的 -configuration（缺省用 Scheme 的设置）": (
        "-configuration for xcodebuild (default: the scheme's setting)",
        "xcodebuild 的 -configuration（預設使用 Scheme 的設定）",
        "xcodebuild の -configuration（既定はスキームの設定）",
        "xcodebuild의 -configuration(기본값: 스킴 설정)"),
    "测试 Target 名与目录（默认 uTermTests）": (
        "Test target name and directory (default uTermTests)",
        "測試 Target 名稱與目錄（預設 uTermTests）",
        "テストターゲット名とディレクトリ（既定 uTermTests）",
        "테스트 타깃 이름과 디렉터리(기본값 uTermTests)"),
    "xcodebuild 的 -destination": (
        "-destination for xcodebuild",
        "xcodebuild 的 -destination",
        "xcodebuild の -destination",
        "xcodebuild의 -destination"),
    "分给远端的测试耗时比例（0..1，默认 0.65）": (
        "Share of test time assigned to the remote Mac (0..1, default 0.65)",
        "分給遠端的測試耗時比例（0..1，預設 0.65）",
        "リモートに割り当てるテスト時間の比率（0..1、既定 0.65）",
        "원격 Mac에 배정할 테스트 시간 비율(0..1, 기본값 0.65)"),
    "只跑这些测试类（如 RemoteMacDesktopTests），可重复": (
        "Only run these test classes (e.g. RemoteMacDesktopTests); repeatable",
        "只執行這些測試類別（如 RemoteMacDesktopTests），可重複",
        "これらのテストクラスだけを実行（例：RemoteMacDesktopTests、複数指定可）",
        "이 테스트 클래스만 실행(예: RemoteMacDesktopTests), 여러 번 지정 가능"),
    "只打印分片计划，不执行测试": (
        "Only print the shard plan; don't run tests",
        "只列出分片計畫，不執行測試",
        "分割計画を表示するだけで、テストは実行しない",
        "분할 계획만 출력하고 테스트는 실행하지 않음"),
    "离线（只用本机）": (
        "Offline (this Mac only)",
        "離線（只用本機）",
        "オフライン（この Mac のみ）",
        "오프라인(이 Mac만 사용)"),
    "那台 Mac 上的命令失败（退出码 {code}），不会在本机重跑": (
        "The command failed on the other Mac (exit code {code}); it won't be re-run on this Mac",
        "那台 Mac 上的指令失敗（結束代碼 {code}），不會在本機重新執行",
        "相手の Mac でコマンドが失敗しました（終了コード {code}）。この Mac では再実行しません",
        "상대 Mac에서 명령이 실패했습니다(종료 코드 {code}). 이 Mac에서 다시 실행하지 않습니다"),
    "工作区已同步（推 {push} · 拉 {pull} · 冲突 {conflicts}，耗时 {ms} ms）": (
        "Workspace synced (pushed {push} · pulled {pull} · conflicts {conflicts}, {ms} ms)",
        "工作區已同步（推送 {push} · 拉取 {pull} · 衝突 {conflicts}，耗時 {ms} ms）",
        "ワークスペースを同期しました（送信 {push} · 取得 {pull} · 競合 {conflicts}、{ms} ms）",
        "작업 공간 동기화 완료(보냄 {push} · 받음 {pull} · 충돌 {conflicts}, {ms} ms)"),
    "没有找到在线的算力 Mac（确认雷电或局域网连着，或用 -M 指定）": (
        "No compute Mac is online (check the Thunderbolt or local network connection, or pick one with -M)",
        "沒有找到在線的運算 Mac（確認雷電或區域網路已連線，或用 -M 指定）",
        "オンラインのコンピュート用 Mac が見つかりません（Thunderbolt かローカルネットワークの接続を確認するか、-M で指定）",
        "온라인인 연산용 Mac이 없습니다(Thunderbolt 또는 로컬 네트워크 연결을 확인하거나 -M으로 지정)"),
    "已停用并摘除受管段落（已记下退订）": (
        "Disabled and removed the managed section (opted out)",
        "已停用並移除受管段落（已記下退訂）",
        "無効にして管理セクションを削除しました（オプトアウト済み）",
        "자동 관리를 끄고 관리 섹션을 제거했습니다(해제 기록됨)"),
    "算力 Mac 不在线，没法在那边建 Agent Worktree": (
        "The compute Mac is offline, so the agent worktree can't be created there",
        "運算 Mac 不在線，無法在那邊建立 Agent Worktree",
        "コンピュート用 Mac がオフラインのため、Agent Worktree を作成できません",
        "연산용 Mac이 오프라인이라 Agent Worktree를 만들 수 없습니다"),
    "未知的 workspace 子命令：{action}": (
        "Unknown workspace subcommand: {action}",
        "未知的 workspace 子指令：{action}",
        "不明な workspace サブコマンド：{action}",
        "알 수 없는 workspace 하위 명령: {action}"),
    "无（被信号终止）": (
        "none (killed by a signal)",
        "無（被訊號終止）",
        "なし（シグナルで終了）",
        "없음(시그널로 종료됨)"),
    "没有在线的算力 Mac，且指定了 --require-remote：不在本机执行": (
        "No compute Mac is online and --require-remote was given, so nothing was run on this Mac",
        "沒有在線的運算 Mac，且指定了 --require-remote：不在本機執行",
        "オンラインのコンピュート用 Mac がなく、--require-remote が指定されているため、この Mac では実行しません",
        "온라인인 연산용 Mac이 없고 --require-remote가 지정되어 이 Mac에서 실행하지 않았습니다"),
    "没有可用的算力 Mac，按 compute-macs.json 的设置不在本机执行": (
        "No compute Mac is available, and compute-macs.json says not to run on this Mac instead",
        "沒有可用的運算 Mac，按 compute-macs.json 的設定不在本機執行",
        "利用できるコンピュート用 Mac がなく、compute-macs.json の設定によりこの Mac では実行しません",
        "사용할 수 있는 연산용 Mac이 없으며 compute-macs.json 설정에 따라 이 Mac에서 실행하지 않습니다"),
    "{path} 读不懂，没有选择算力 Mac。修好它，或用 -M 指定": (
        "{path} can't be understood, so no compute Mac was chosen. Fix it, or name one with -M",
        "{path} 讀不懂，沒有選擇運算 Mac。修好它，或用 -M 指定",
        "{path} を解釈できないため、コンピュート用 Mac を選びませんでした。修正するか、-M で指定してください",
        "{path}을(를) 해석할 수 없어 연산용 Mac을 선택하지 않았습니다. 고치거나 -M으로 지정하세요"),
    "没有找到 .xcodeproj，请用 --project 指定": (
        "No .xcodeproj found; specify one with --project",
        "沒有找到 .xcodeproj，請用 --project 指定",
        ".xcodeproj が見つかりません。--project で指定してください",
        ".xcodeproj를 찾지 못했습니다. --project로 지정하세요"),
    "{path} 不在 ~/Workspace 下，没法自动对应到另一台 Mac 上的路径。先运行 `utermctl workspace init --remote-path <那台 Mac 上的绝对路径>` 登记一次": (
        "{path} is not under ~/Workspace, so it can't be mapped to a path on the other Mac automatically. Register it once with `utermctl workspace init --remote-path <absolute path on that Mac>`",
        "{path} 不在 ~/Workspace 下，無法自動對應到另一台 Mac 上的路徑。請先執行 `utermctl workspace init --remote-path <那台 Mac 上的絕對路徑>` 登記一次",
        "{path} は ~/Workspace の下にないため、相手の Mac 上のパスに自動で対応付けられません。`utermctl workspace init --remote-path <相手の Mac 上の絶対パス>` で一度登録してください",
        "{path}은(는) ~/Workspace 아래에 없어 상대 Mac의 경로에 자동으로 대응할 수 없습니다. `utermctl workspace init --remote-path <상대 Mac의 절대 경로>`로 한 번 등록하세요"),
    "本地工作区目录不存在：{path}": (
        "Local workspace directory doesn't exist: {path}",
        "本機工作區目錄不存在：{path}",
        "ローカルのワークスペースディレクトリが存在しません：{path}",
        "로컬 작업 공간 디렉터리가 없습니다: {path}"),
    "本机有目录读不了，这一轮不同步（避免把读不到的文件当成已删除）：{paths}": (
        "Some directories on this Mac can't be read, so this round didn't sync (unreadable files must not be treated as deleted): {paths}",
        "本機有目錄無法讀取，這一輪不同步（避免把讀不到的檔案當成已刪除）：{paths}",
        "この Mac に読み取れないディレクトリがあるため、今回は同期しません（読めないファイルを削除済みとみなさないため）：{paths}",
        "이 Mac에 읽을 수 없는 디렉터리가 있어 이번에는 동기화하지 않았습니다(읽지 못한 파일을 삭제된 것으로 보지 않기 위해): {paths}"),
    "预览：推 {push} · 拉 {pull} · 远端删 {rdel} · 本机删 {ldel} · 冲突 {conflicts}": (
        "Preview: push {push} · pull {pull} · delete remote {rdel} · delete local {ldel} · conflicts {conflicts}",
        "預覽：推送 {push} · 拉取 {pull} · 刪除遠端 {rdel} · 刪除本機 {ldel} · 衝突 {conflicts}",
        "プレビュー：送信 {push} · 取得 {pull} · リモート削除 {rdel} · ローカル削除 {ldel} · 競合 {conflicts}",
        "미리 보기: 보냄 {push} · 받음 {pull} · 원격 삭제 {rdel} · 로컬 삭제 {ldel} · 충돌 {conflicts}"),
    "有目录和文件互相顶替的冲突，已停下、两边都没动，请手动处理后再同步：{paths}": (
        "A directory and a file replaced each other on the two sides. Stopped without changing either side; resolve it by hand and sync again: {paths}",
        "有目錄和檔案互相取代的衝突，已停止、兩邊都沒動，請手動處理後再同步：{paths}",
        "ディレクトリとファイルが入れ替わる競合があるため、どちらも変更せずに停止しました。手動で解決してから再同期してください：{paths}",
        "디렉터리와 파일이 서로 바뀐 충돌이 있어 양쪽 모두 변경하지 않고 멈췄습니다. 직접 해결한 뒤 다시 동기화하세요: {paths}"),
    "两台 Mac 上有 {count} 个文件都改过，已停下、两边都没动。先运行 `utermctl workspace sync` 决定保留哪一边（--prefer local|remote，被覆盖的一边会先备份）：{paths}": (
        "{count} files changed on both Macs. Stopped without changing either side. Run `utermctl workspace sync` first to choose which side to keep (--prefer local|remote; the overwritten side is backed up first): {paths}",
        "兩台 Mac 上有 {count} 個檔案都改過，已停止、兩邊都沒動。請先執行 `utermctl workspace sync` 決定保留哪一邊（--prefer local|remote，被覆蓋的一邊會先備份）：{paths}",
        "両方の Mac で変更されたファイルが {count} 件あるため、どちらも変更せずに停止しました。先に `utermctl workspace sync` を実行して残す側を選んでください（--prefer local|remote。上書きされる側は先にバックアップされます）：{paths}",
        "두 Mac에서 모두 바뀐 파일이 {count}개 있어 양쪽 모두 변경하지 않고 멈췄습니다. 먼저 `utermctl workspace sync`를 실행해 남길 쪽을 정하세요(--prefer local|remote, 덮어쓰이는 쪽은 먼저 백업됨): {paths}"),
    "这一轮要删掉本机 {local} 个、那台 Mac 上 {remote} 个文件，数量异常，已停下、两边都没动。确认无误后加 --allow-mass-delete 再运行 `utermctl workspace sync`": (
        "This round would delete {local} files on this Mac and {remote} on the other Mac, which looks wrong. Stopped without changing either side. If it's intended, run `utermctl workspace sync` again with --allow-mass-delete",
        "這一輪要刪除本機 {local} 個、那台 Mac 上 {remote} 個檔案，數量異常，已停止、兩邊都沒動。確認無誤後加上 --allow-mass-delete 再執行 `utermctl workspace sync`",
        "今回はこの Mac で {local} 件、相手の Mac で {remote} 件のファイルを削除することになり、数が異常なため、どちらも変更せずに停止しました。意図どおりなら --allow-mass-delete を付けて `utermctl workspace sync` を再実行してください",
        "이번에 이 Mac에서 {local}개, 상대 Mac에서 {remote}개 파일을 삭제하게 되어 수가 비정상적이므로 양쪽 모두 변경하지 않고 멈췄습니다. 의도한 것이면 --allow-mass-delete를 붙여 `utermctl workspace sync`를 다시 실행하세요"),
    "这些路径在本机要穿过符号链接或越出工作区，没有拉取：{paths}": (
        "These paths would go through a symbolic link or leave the workspace on this Mac, so they weren't pulled: {paths}",
        "這些路徑在本機要穿過符號連結或超出工作區，沒有拉取：{paths}",
        "これらのパスはこの Mac でシンボリックリンクを通るかワークスペースの外に出るため、取得しませんでした：{paths}",
        "이 경로들은 이 Mac에서 심볼릭 링크를 거치거나 작업 공간을 벗어나므로 가져오지 않았습니다: {paths}"),
    "已启用全局规则自动维护（{count} 个工具已写入）": (
        "Automatic upkeep of global rules enabled ({count} tools written)",
        "已啟用全域規則自動維護（{count} 個工具已寫入）",
        "グローバルルールの自動メンテナンスを有効にしました（{count} 個のツールに書き込み済み）",
        "전역 규칙 자동 관리를 켰습니다({count}개 도구에 기록됨)"),
    "已退订自动维护": (
        "Opted out of automatic upkeep",
        "已退訂自動維護",
        "自動メンテナンスはオプトアウト済みです",
        "자동 관리가 해제되어 있습니다"),
    "在线（{mac}{speed}）": (
        "Online ({mac}{speed})",
        "在線（{mac}{speed}）",
        "オンライン（{mac}{speed}）",
        "온라인({mac}{speed})"),
    "算力 Mac 不在线，这次没有同步（本机照常可用）": (
        "The compute Mac is offline, so nothing was synced (this Mac works as usual)",
        "運算 Mac 不在線，這次沒有同步（本機照常可用）",
        "コンピュート用 Mac がオフラインのため、今回は同期しませんでした（この Mac は通常どおり使えます）",
        "연산용 Mac이 오프라인이라 이번에는 동기화하지 않았습니다(이 Mac은 평소대로 사용 가능)"),
    "--pull 只能是工作区里的相对路径（不能是 .、..、绝对路径，也不能穿过符号链接）：{path}": (
        "--pull must be a relative path inside the workspace (not ., .., an absolute path, or through a symbolic link): {path}",
        "--pull 只能是工作區裡的相對路徑（不能是 .、..、絕對路徑，也不能穿過符號連結）：{path}",
        "--pull にはワークスペース内の相対パスだけを指定できます（.、..、絶対パス、シンボリックリンク経由は不可）：{path}",
        "--pull에는 작업 공간 안의 상대 경로만 쓸 수 있습니다(., .., 절대 경로, 심볼릭 링크 경유는 불가): {path}"),
    "在本机执行完（退出码 {code}，{ms} ms）": (
        "Ran on this Mac (exit code {code}, {ms} ms)",
        "已在本機執行完（結束代碼 {code}，{ms} ms）",
        "この Mac で実行しました（終了コード {code}、{ms} ms）",
        "이 Mac에서 실행했습니다(종료 코드 {code}, {ms} ms)"),
    "在 {path} 下没有找到任何 XCTestCase 测试类": (
        "No XCTestCase test classes found under {path}",
        "在 {path} 下沒有找到任何 XCTestCase 測試類別",
        "{path} の下に XCTestCase のテストクラスが見つかりません",
        "{path} 아래에서 XCTestCase 테스트 클래스를 찾지 못했습니다"),
    "分片计划：远端 {rn} 个类（权重 {rw:.2f}s）· 本机 {ln} 个类（权重 {lw:.2f}s）": (
        "Shard plan: remote {rn} classes (weight {rw:.2f}s) · local {ln} classes (weight {lw:.2f}s)",
        "分片計畫：遠端 {rn} 個類別（權重 {rw:.2f}s）· 本機 {ln} 個類別（權重 {lw:.2f}s）",
        "分割計画：リモート {rn} クラス（重み {rw:.2f}s）· ローカル {ln} クラス（重み {lw:.2f}s）",
        "분할 계획: 원격 {rn}개 클래스(가중치 {rw:.2f}s) · 로컬 {ln}개 클래스(가중치 {lw:.2f}s)"),
    "那台 Mac 上的清单不完整（被截断或有目录读不了），这一轮不同步，两边都没动。可以用 --exclude 排除读不了的目录：{paths}": (
        "The file list from the other Mac is incomplete (truncated or some directories are unreadable), so this round didn't sync and neither side changed. You can skip unreadable directories with --exclude: {paths}",
        "那台 Mac 上的清單不完整（被截斷或有目錄無法讀取），這一輪不同步，兩邊都沒動。可以用 --exclude 排除無法讀取的目錄：{paths}",
        "相手の Mac のファイル一覧が不完全なため（切り詰められたか読み取れないディレクトリがある）、今回は同期せず、どちらも変更していません。読み取れないディレクトリは --exclude で除外できます：{paths}",
        "상대 Mac의 파일 목록이 불완전해(잘렸거나 읽을 수 없는 디렉터리가 있음) 이번에는 동기화하지 않았고 양쪽 모두 변경하지 않았습니다. 읽을 수 없는 디렉터리는 --exclude로 제외할 수 있습니다: {paths}"),
    "那台 Mac 上的 uTerm 版本不会报告读不了的目录，没法确认这些文件真的被删了，已停下、两边都没动。请把那台 Mac 上的 uTerm 更新到最新版本：{paths}": (
        "The uTerm version on the other Mac doesn't report unreadable directories, so these files can't be confirmed as deleted. Stopped without changing either side. Update uTerm on that Mac to the latest version: {paths}",
        "那台 Mac 上的 uTerm 版本不會回報無法讀取的目錄，無法確認這些檔案真的被刪除了，已停止、兩邊都沒動。請把那台 Mac 上的 uTerm 更新到最新版本：{paths}",
        "相手の Mac の uTerm は読み取れないディレクトリを報告しないバージョンのため、これらのファイルが本当に削除されたか確認できず、どちらも変更せずに停止しました。相手の Mac の uTerm を最新バージョンにアップデートしてください：{paths}",
        "상대 Mac의 uTerm 버전은 읽을 수 없는 디렉터리를 보고하지 않아 이 파일들이 정말 삭제됐는지 확인할 수 없으므로 양쪽 모두 변경하지 않고 멈췄습니다. 상대 Mac의 uTerm을 최신 버전으로 업데이트하세요: {paths}"),
    "规范路径已存在且指向别的目录：{path}": (
        "The canonical path already exists and points to a different directory: {path}",
        "規範路徑已存在且指向別的目錄：{path}",
        "正規パスはすでに存在し、別のディレクトリを指しています：{path}",
        "표준 경로가 이미 있고 다른 디렉터리를 가리킵니다: {path}"),
    "在那台 Mac 上建目录失败：{output}": (
        "Couldn't create the directories on the other Mac: {output}",
        "在那台 Mac 上建立目錄失敗：{output}",
        "相手の Mac でディレクトリを作成できませんでした：{output}",
        "상대 Mac에서 디렉터리를 만들지 못했습니다: {output}"),
    "这些文件没有动（读不了、不是 UTF-8 或标记不成对）：{paths}": (
        "These files were left untouched (unreadable, not UTF-8, or with unpaired markers): {paths}",
        "這些檔案沒有更動（無法讀取、不是 UTF-8 或標記不成對）：{paths}",
        "これらのファイルは変更していません（読み取れない、UTF-8 ではない、またはマーカーが対になっていない）：{paths}",
        "이 파일들은 건드리지 않았습니다(읽을 수 없거나, UTF-8이 아니거나, 표시가 짝이 맞지 않음): {paths}"),
    "本机的 {path} 是目录，那台 Mac 上是文件，没有覆盖": (
        "{path} is a directory on this Mac but a file on the other Mac, so it wasn't overwritten",
        "本機的 {path} 是目錄，那台 Mac 上是檔案，沒有覆蓋",
        "この Mac の {path} はディレクトリですが、相手の Mac ではファイルのため、上書きしませんでした",
        "이 Mac의 {path}은(는) 디렉터리인데 상대 Mac에서는 파일이라 덮어쓰지 않았습니다"),
    "备份 {path} 没成功，已停下、两边都没动": (
        "Couldn't back up {path}. Stopped without changing either side",
        "備份 {path} 沒有成功，已停止、兩邊都沒動",
        "{path} をバックアップできなかったため、どちらも変更せずに停止しました",
        "{path}을(를) 백업하지 못해 양쪽 모두 변경하지 않고 멈췄습니다"),
    "--remote-path 必须是那台 Mac 上的绝对路径：{path}": (
        "--remote-path must be an absolute path on the other Mac: {path}",
        "--remote-path 必須是那台 Mac 上的絕對路徑：{path}",
        "--remote-path には相手の Mac 上の絶対パスを指定してください：{path}",
        "--remote-path는 상대 Mac의 절대 경로여야 합니다: {path}"),
    "那台 Mac 上的 {remote} 已经登记给了 {local}，两个工作区不能共用一个远端目录。用 --remote-path 换一个": (
        "{remote} on the other Mac is already registered to {local}; two workspaces can't share one remote directory. Pick another with --remote-path",
        "那台 Mac 上的 {remote} 已經登記給了 {local}，兩個工作區不能共用一個遠端目錄。請用 --remote-path 換一個",
        "相手の Mac の {remote} はすでに {local} に登録されています。2 つのワークスペースで 1 つのリモートディレクトリは共有できません。--remote-path で別の場所を指定してください",
        "상대 Mac의 {remote}은(는) 이미 {local}에 등록되어 있습니다. 두 작업 공간이 원격 디렉터리 하나를 함께 쓸 수 없으니 --remote-path로 다른 곳을 지정하세요"),
    "已在 {mac} 的 {files} 里加入 uTerm 算力底座的说明段落。不想要的话，在那台 Mac 上运行 `utermctl workspace agent-rules --disable`，或建一个空文件 ~/.local/bin/.uterm-no-agent-rules": (
        "Added a uTerm compute dock section to {files} on {mac}. To undo, run `utermctl workspace agent-rules --disable` on that Mac, or create an empty file ~/.local/bin/.uterm-no-agent-rules",
        "已在 {mac} 的 {files} 裡加入 uTerm 運算底座的說明段落。不想要的話，請在那台 Mac 上執行 `utermctl workspace agent-rules --disable`，或建立一個空檔案 ~/.local/bin/.uterm-no-agent-rules",
        "{mac} の {files} に uTerm コンピュートドックの説明セクションを追加しました。不要な場合は、その Mac で `utermctl workspace agent-rules --disable` を実行するか、空のファイル ~/.local/bin/.uterm-no-agent-rules を作成してください",
        "{mac}의 {files}에 uTerm 연산 도크 안내 섹션을 추가했습니다. 원하지 않으면 그 Mac에서 `utermctl workspace agent-rules --disable`을 실행하거나 빈 파일 ~/.local/bin/.uterm-no-agent-rules를 만드세요"),
    "自动维护已就绪（{count} 个工具已写入）": (
        "Automatic upkeep is ready ({count} tools written)",
        "自動維護已就緒（{count} 個工具已寫入）",
        "自動メンテナンスの準備ができています（{count} 個のツールに書き込み済み）",
        "자동 관리 준비됨({count}개 도구에 기록됨)"),
    "解包后没有找到 {path}": (
        "{path} wasn't found after unpacking",
        "解開後沒有找到 {path}",
        "展開後に {path} が見つかりません",
        "압축을 푼 뒤 {path}을(를) 찾지 못했습니다"),
    "git bundle 失败：{output}": (
        "git bundle failed: {output}",
        "git bundle 失敗：{output}",
        "git bundle に失敗しました：{output}",
        "git bundle 실패: {output}"),
    "在那台 Mac 上导入 Git 对象失败：{output}": (
        "Couldn't import the Git objects on the other Mac: {output}",
        "在那台 Mac 上匯入 Git 物件失敗：{output}",
        "相手の Mac で Git オブジェクトを取り込めませんでした：{output}",
        "상대 Mac에서 Git 객체를 가져오지 못했습니다: {output}"),
}
