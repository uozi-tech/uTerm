SHELL := /bin/sh

# 维护者的内部配置（团队号、签名身份、发版）；没有 internal/ 时跳过，见 CONTRIBUTING.md。
-include internal/config.mk

APP_NAME := uTerm
PROJECT := uTerm.xcodeproj
SCHEME := uTerm
CONFIGURATION ?= Release
TEST_CONFIGURATION ?= Debug
DESTINATION ?= platform=macOS

# iOS/iPadOS 模拟器目标（uTermMobile scheme + uTermMobileTests bundle）。
# 换机器：make test-mobile MOBILE_DESTINATION='platform=iOS Simulator,name=iPad Pro 11-inch (M5)'
# 这台机器上没有 iOS 模拟器运行时的话先跑一次 `xcodebuild -downloadPlatform iOS`（8.5GB）。
MOBILE_SCHEME ?= uTermMobile
# 默认取 Xcode 27 自带的那台；探针读数按 iOS 27 校准过（uTermMobileTests/README.md「iOS 27 复量」）。
MOBILE_DESTINATION ?= platform=iOS Simulator,name=iPhone 18 Pro

BUILD_DIR := build
DERIVED_DATA := $(BUILD_DIR)/DerivedData
APP_PATH := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/$(APP_NAME).app

# 公开构建不写死团队号与签名身份：DEVELOPMENT_TEAM 来自 Config/Local.xcconfig（或命令行 TEAM_ID=…），
# CODE_SIGN_IDENTITY 为空时走自动签名。维护者的值在 internal/config.mk。
DEVELOPMENT_TEAM_ARG := $(if $(TEAM_ID),DEVELOPMENT_TEAM=$(TEAM_ID),)
CODE_SIGN_IDENTITY_ARG := $(if $(CODE_SIGN_IDENTITY),CODE_SIGN_IDENTITY="$(CODE_SIGN_IDENTITY)",)
CODE_SIGN_STYLE := $(if $(CODE_SIGN_IDENTITY),Manual,Automatic)
TIMESTAMP_ARG := $(if $(CODE_SIGN_IDENTITY),OTHER_CODE_SIGN_FLAGS=--timestamp,)
ENTITLEMENTS_ARG := $(if $(CODE_SIGN_IDENTITY),CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO,)
SIGNING_ARGS := CODE_SIGN_STYLE=$(CODE_SIGN_STYLE) ENABLE_HARDENED_RUNTIME=YES $(DEVELOPMENT_TEAM_ARG) $(CODE_SIGN_IDENTITY_ARG) $(TIMESTAMP_ARG) $(ENTITLEMENTS_ARG)
# 发布 archive 钉住 Package.resolved：依赖版本可复现，且远端偶发不可达时不会整条失败。
# 想让它照常联网解析依赖就传空值：make archive-mobile MOBILE_PACKAGE_ARGS=
MOBILE_PACKAGE_ARGS ?= -onlyUsePackageVersionsFromResolvedFile
# macOS archive 同理：默认钉在 Package.resolved 上、不联网刷新依赖镜像。uAppKit ≥ 1.4.6 的清单曾用 SSH 形式引用
# swift-nio / swift-log 等，与根工程的 https 形式同名异址，Xcode 的 SwiftPM 在「Updating from …」阶段会互锁挂死（0% CPU、无 git 子进程）。
# 想照常联网解析依赖就传空值：make release PACKAGE_ARGS=
PACKAGE_ARGS ?= -disableAutomaticPackageResolution -skipPackageUpdates
TEST_WORKERS ?= 6
DOCK_TEST_WORKERS ?= 12
MOBILE_TEST_WORKERS ?= 3
INSTALL_DIR := /Applications
INSTALLED_APP := $(INSTALL_DIR)/$(APP_NAME).app
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
VERSION_XCCONFIG := Config/Version.xcconfig
# Single source of truth: read MARKETING_VERSION from the xcconfig; allow VERSION override.
VERSION ?= $(shell scripts/bump-version.sh print)
# iOS 的版本号是**另一份**真值源（Config/VersionMobile.xcconfig，由 uTermMobile /
# uTermMobileTests 的 target 级 baseConfigurationReference 叠在 project 级之上覆盖）。
# 两个平台在各自的商店里独立递增，所有 mobile 目标一律读 MOBILE_VERSION，不要用 VERSION。
MOBILE_VERSION_XCCONFIG := Config/VersionMobile.xcconfig
MOBILE_VERSION ?= $(shell scripts/bump-version.sh --mobile print)
# Build id; matches the "Set Build Number" Run Script (git commit count).
# build 号 = git 提交数 + Config/BuildNumberOffset（与 pbxproj 里四份 Set Build Number Run Script 同一算法；
# 偏移量的来历见 CLAUDE.md「Build Versioning」，只能调大不能调小）。
# 一次 make 只算一次（`:=`；原来的 `?=` 是递归展开，每用一次就重跑一遍 git），再经 UTERM_BUILD_NUMBER 交给
# 每一条 xcodebuild：各 target 的 Set Build Number 在构建中各自的时刻跑，构建途中有人提交时，App 和包里的远控进程
# 会拿到不同的号，远控进程见号不同就当自己是旧进程、退出不服务（2026-11-26：远控 1571 / App 1572）。
ifeq ($(origin BUILD_NUMBER),undefined)
BUILD_NUMBER := $(shell echo $$(( $$(git rev-list --count HEAD) + $$(cat Config/BuildNumberOffset 2>/dev/null || echo 0) )))
endif
BUILD_NUMBER_ARG = UTERM_BUILD_NUMBER=$(BUILD_NUMBER)

# Xcode 27 编译缓存（CAS）+ Prefix Mapping + 关索引：跨 DerivedData / worktree / 双机近 100% 命中。
# SWIFT_ENABLE_PROJECT_PREFIX_MAPPING 只覆盖 PROJECT_TEMP_DIR / BUILT_PRODUCTS_DIR，额外映射
# $(DERIVED_DATA_ABS)=/^dd 以覆盖 GeneratedModuleMaps 与 SourcePackages（并解开 /tmp 等符号链接）。
# utermctl offload 会通过 UTERM_CAS_PATH 传入母舰共享目录（/Users/Shared/Workspace/.uterm/cas-cache）；
# 本机默认复用全局 Xcode CAS。临时关闭可传空值：make build XCODE_CACHE_ARGS=
XCODE_CAS_PATH ?= $(or $(UTERM_CAS_PATH),$(HOME)/Library/Developer/Xcode/DerivedData/CompilationCache.noindex)
WORKTREE_ROOT := $(realpath $(CURDIR))
DERIVED_DATA_ABS := $(shell python3 -B -c 'import os,sys; p=os.path.abspath(sys.argv[1]); print(os.path.join(os.path.realpath(os.path.dirname(p)), os.path.basename(p)))' "$(DERIVED_DATA)")
XCODE_PREFIX_MAPPINGS := $(subst $(eval) ,\ ,$(DERIVED_DATA_ABS))=/^dd $(subst $(eval) ,\ ,$(WORKTREE_ROOT))=/^wt
XCODE_CACHE_ARGS ?= \
	COMPILATION_CACHE_ENABLE_CACHING=YES \
	COMPILATION_CACHE_CAS_PATH="$(XCODE_CAS_PATH)" \
	SWIFT_ENABLE_PREFIX_MAPPING=YES \
	SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
	CLANG_ENABLE_PREFIX_MAPPING=YES \
	CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
	SWIFT_OTHER_PREFIX_MAPPINGS="$(XCODE_PREFIX_MAPPINGS)" \
	CLANG_OTHER_PREFIX_MAPPINGS="$(XCODE_PREFIX_MAPPINGS)" \
	COMPILER_INDEX_STORE_ENABLE=NO \
	INDEX_ENABLE_DATA_STORE=NO
# 开启 Prefix Mapping 后 #filePath 会改写为 /^src 或 /^wt，由测试 helper（testRepoRoot）优先读这个环境变量。
export TEST_RUNNER_UTERM_REPO_ROOT ?= $(WORKTREE_ROOT)

.DEFAULT_GOAL := help

.PHONY: help gallery gallery-diff test-fast test-unit test-probes test-dock test-relay-e2e test-provider-server test-provider-e2e test-weak-network test-network-lab relay-dist test-mobile-fast test-mobile-unit test-mobile-probes list print-version print-build set-version bump-patch bump-minor bump-major \
	print-version-mobile set-version-mobile bump-patch-mobile bump-minor-mobile bump-major-mobile tag-mobile \
	engine engine-build check-engine mdcore mdcore-build check-mdcore holder agentd test-holder test-holder-e2e test-rdma-core build offload-build test test-mobile shard-test build-utermctl check-cli check-scripts check-agentd check-skills check-cloudkit-schema clean install \
	sync-strings sync-strings-build check-strings check-translations tag

help::
	@printf '%s\n' 'uTerm packaging commands:'
	@printf '%s\n' ''
	@printf '%s\n' '  make print-version                     Print current MARKETING_VERSION'
	@printf '%s\n' '  make print-build                       Print build number (git count + Config/BuildNumberOffset)'
	@printf '%s\n' '  make set-version VERSION=x.y.z         Set the semantic version'
	@printf '%s\n' '  make bump-patch|bump-minor|bump-major  Increment the semantic version'
	@printf '%s\n' '  make engine                            Put the Ghostty xcframeworks into vendor/libghostty-spm/BinaryTarget'
	@printf '%s\n' '  make mdcore                            Put MDCore.xcframework (vendor/markdown-core) into Packages/MarkdownCore/BinaryTarget'
	@printf '%s\n' '  make build                             Build the macOS app in Release mode'
	@printf '%s\n' '  make offload-build                     Offload build to Thunderbolt compute dock (auto local fallback)'
	@printf '%s\n' '  make test                              Run tests with xcodebuild'
	@printf '%s\n' '  make shard-test                        Run XCTest sharded across Thunderbolt compute dock + local Mac'
	@printf '%s\n' '  make test-mobile                       Run uTermMobileTests on an iOS Simulator'
	@printf '%s\n' '  make test-fast                         Run tests in parallel, recheck failures serially'
	@printf '%s\n' '  make test-unit                         Run macOS unit test plan (skip env-gated probes/live/snapshots)'
	@printf '%s\n' '  make test-probes                       Run macOS opt-in probe/live/snapshot test plan'
	@printf '%s\n' '  make test-dock                         Run the full suite on a paired compute Mac, recheck failures here'
	@printf '%s\n' '  make gallery [GALLERY_FILTER=子串]       Render every macOS window (light+dark) → build/ui-gallery/latest/index.html'
	@printf '%s\n' '  make gallery-diff GALLERY_BEFORE=dir     Compare a saved gallery run with latest (changed only)'
	@printf '%s\n' '  make test-mobile-fast                  Same for uTermMobileTests'
	@printf '%s\n' '  make test-mobile-unit                  Run iOS unit test plan (skip uTermMobileTests/Probes)'
	@printf '%s\n' '  make test-mobile-probes                Run iOS Probes test plan (uTermMobileTests/Probes)'
	@printf '%s\n' '  make holder                            Build the host session holder (holder/, Go) into the app resources'
	@printf '%s\n' '  make test-holder                       Run the session holder tests (unit + real PTY)'
	@printf '%s\n' '  make test-holder-e2e                   Run the session holder end-to-end tests through a real sshd (docker)'
	@printf '%s\n' '  make test-rdma-core                    Run the Thunderbolt RDMA core tests on fake verbs (ASan/UBSan + TSan)'
	@printf '%s\n' '  make test-relay-e2e                    Run end-to-end tests through a real uterm-relay'
	@printf '%s\n' '  make test-provider-server              Run the reference Provider tests (provider-testserver/, Go)'
	@printf '%s\n' '  make test-provider-e2e                 Run the Provider interop tests against the reference Provider (gateway, 4 link kinds, renew)'
	@printf '%s\n' '  make test-weak-network                 Run the remote weak-network matrix, write build/remote-weak-network-baseline.md'
	@printf '%s\n' '  make test-network-lab                  Run the cellular + Wi-Fi weak-network lab, write build/remote-network-lab-report.md'
	@printf '%s\n' '  make relay-dist                        Build uterm-relay for linux amd64/arm64 into build/relay'
	@printf '%s\n' '  make build-utermctl                    Rebuild scripts/utermctl from scripts/utermctl_src/'
	@printf '%s\n' '  make check-cli                         Self-test scripts/utermctl and the console bridge (no Xcode, no uTerm)'
	@printf '%s\n' '  make check-scripts                     Run offline self-tests for build/sync/version/schema scripts'
	@printf '%s\n' '  make check-agentd                      Fail if anything agentd offers is not registered as wired, todo or skipped'
	@printf '%s\n' '  make check-skills                      Run the bundled skills / utermctl tests'
	@printf '%s\n' '  make check-cloudkit-schema             Diff @Model against the deployed CloudKit schema'
	@printf '%s\n' '  make sync-strings                      Build both targets, merge new strings into Localizable.xcstrings'
	@printf '%s\n' '  make check-strings                     Same, but only fail if the catalog is behind the code'
	@printf '%s\n' '  make check-translations                Fail if any catalog key lacks any of the 17 target languages or has mismatched placeholders'
	@printf '%s\n' '  make clean                             Remove build artifacts'
	@printf '%s\n' '  make install                           Install the app to /Applications'
	@printf '%s\n' ''
	@printf '%s\n' '  iOS:'
	@printf '%s\n' '  make print-version-mobile              Print uTermMobile MARKETING_VERSION'
	@printf '%s\n' '  make set-version-mobile VERSION=x.y.z  Set the uTermMobile semantic version'
	@printf '%s\n' '  make bump-{patch,minor,major}-mobile   Increment the uTermMobile semantic version'
	@printf '%s\n' '  make tag-mobile                        Create the mobile-v<VERSION> git tag'

list:
	xcodebuild -list -project "$(PROJECT)"

print-version:
	@scripts/bump-version.sh print

print-build:
	@echo $(BUILD_NUMBER)

set-version:
	@[ "$(origin VERSION)" = "command line" ] || { echo 'Usage: make set-version VERSION=x.y.z' >&2; exit 1; }
	@scripts/bump-version.sh set "$(VERSION)"

bump-patch:
	@scripts/bump-version.sh patch

bump-minor:
	@scripts/bump-version.sh minor

bump-major:
	@scripts/bump-version.sh major

# 同一个脚本，靠 --mobile 选目标文件（Config/VersionMobile.xcconfig）。
print-version-mobile:
	@scripts/bump-version.sh --mobile print

set-version-mobile:
	@[ "$(origin VERSION)" = "command line" ] || { echo 'Usage: make set-version-mobile VERSION=x.y.z' >&2; exit 1; }
	@scripts/bump-version.sh --mobile set "$(VERSION)"

bump-patch-mobile:
	@scripts/bump-version.sh --mobile patch

bump-minor-mobile:
	@scripts/bump-version.sh --mobile minor

bump-major-mobile:
	@scripts/bump-version.sh --mobile major

# 终端引擎（GhosttyKit + libghostty-vt）的两个 xcframework 不进版本库：按 vendor/libghostty-spm/ENGINE.lock 取 zip、
# 校验 sha256、解到 vendor/libghostty-spm/BinaryTarget/。已是清单要的那一份时什么都不做，所以挂在每个会编工程的目标前面。
# zip 从 UTERM_GHOSTTY_ARTIFACTS=<目录> 取（维护者的目录在 internal/config.mk），没有就退到现编。
# `make clean` 只清 build/，不动 vendor/ 下的这两份。
# 取不到 zip（新克隆的仓库、换了机器；fetch 脚本退出码 3）时退到从上游源码现编（约 10–20 分钟，要联网），
# 设 UTERM_GHOSTTY_NO_BUILD=1 就不退、直接失败。
engine:
	@rc=0; scripts/fetch-ghostty-engine.sh || rc=$$?; \
	if [ $$rc -eq 3 ] && [ -z "$$UTERM_GHOSTTY_NO_BUILD" ]; then \
		echo "取不到引擎 zip，改为从上游源码现编（make engine-build）"; \
		scripts/build-ghostty-engine.sh; \
	else exit $$rc; fi

# 从上游源码现编引擎（scripts/build-ghostty-engine.sh），装进 BinaryTarget/，stamp 记成本机现编。
# 默认只编 macOS + iOS；出正式 zip（升级引擎）用 ENGINE_BUILD_ARGS='--platforms macos,ios,maccatalyst,visionos --pack <目录>'。
engine-build:
	@scripts/build-ghostty-engine.sh $(ENGINE_BUILD_ARGS)

# 只核不取：BinaryTarget/ 里不是清单要的那一份就非零退出。
check-engine:
	@scripts/fetch-ghostty-engine.sh --check

# Markdown 核心（vendor/markdown-core，会话记录以后的 Metal 渲染）：MDCore.xcframework 不进版本库，按
# vendor/markdown-core/MDCORE.lock 取 zip、校验 sha256、解到 Packages/MarkdownCore/BinaryTarget/；已是清单要的那一份（或本机
# 用同一份源码现编过）时什么都不做，所以和 engine 一样挂在每个会编工程的目标前面。zip 从 UTERM_MDCORE_ARTIFACTS=<目录> 取
# （维护者的目录在 internal/config.mk）；取不到 zip、或源码和出 zip 时的不一样（fetch 脚本退出码 3）就用 Odin 现编
# （约 1 分钟，要 brew install odin），设 UTERM_MDCORE_NO_BUILD=1 就不退、直接失败。
mdcore:
	@rc=0; scripts/fetch-mdcore.sh || rc=$$?; \
	if [ $$rc -eq 3 ] && [ -z "$$UTERM_MDCORE_NO_BUILD" ]; then \
		echo "取不到 Markdown 核心的 zip，改为从源码现编（make mdcore-build）"; \
		scripts/build-mdcore.sh; \
	else exit $$rc; fi

# 从 vendor/markdown-core 现编，装进 BinaryTarget/。出 zip：make mdcore-build MDCORE_BUILD_ARGS='--pack <目录>'。
mdcore-build:
	@scripts/build-mdcore.sh $(MDCORE_BUILD_ARGS)

# 只核不取。
check-mdcore:
	@scripts/fetch-mdcore.sh --check

# 主机上的会话保持进程（holder/，Go）：编出 linux amd64 / arm64，压好放进 App 的资源目录（不进版本库）。
# 源码没变时什么都不做，所以和 engine 一样挂在每个会编工程的目标前面。需要 Go。
holder:
	@scripts/build-host-holder.sh

# Code 会话用的执行程序（build/agentd/）。源码不在本仓库里：设 UTERM_AGENTD_SOURCE=<agent-core 源码目录> 就现编，没变不重编；
# 没设就核对放好了没有，缺了构建失败（怎么补见 docs/agent-session.md）。
agentd: check-agentd
	@UTERM_AGENTD_SOURCE="$(UTERM_AGENTD_SOURCE)" scripts/build-agentd.sh --ensure

# 保持进程自己的测试（单元 + 真 PTY，本机）。
test-holder:
	cd holder && GOWORK=off go vet ./... && GOWORK=off go test -race -count=1 ./...

# 经真实 sshd（docker 容器）的端到端用例；测量延迟 / 吞吐加 UTERM_HOLDER_MEASURE=1。
test-holder-e2e:
	holder/scripts/e2e.sh

# 雷电 RDMA 核心（uTermShellAgent/RDMABridgeCore.c）的硬件无关测试：假 verbs、ASan + UBSan 与 TSan 各跑一遍。
test-rdma-core:
	scripts/rdma-core-test/run.sh

build: engine mdcore holder agentd
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		$(XCODE_CACHE_ARGS) \
		$(SIGNING_ARGS) \
		build

# 雷电算力母舰卸载构建（母舰在线时自动增量热镜像并复用共享 LLVM CAS 缓存，拔线离线时 0 报错退回本机执行）。
offload-build: engine mdcore holder agentd
	python3 -B scripts/utermctl offload -- xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		$(PACKAGE_ARGS) \
		build

# 双机算力叠加分片并行跑 XCTest（默认按历史耗时 65% 母舰 + 35% 本机切分，离线自动退回本机）。
shard-test: engine mdcore holder agentd
	$(BUILD_NUMBER_ARG) python3 -B scripts/utermctl shard-test \
		--project "$(PROJECT)" \
		--scheme "$(SCHEME)" \
		--configuration "$(TEST_CONFIGURATION)" \
		--destination "$(DESTINATION)"

test: engine mdcore holder agentd
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		$(XCODE_CACHE_ARGS) \
		test

# 并行全量，失败用例再串行复核一遍，见 scripts/test-parallel.sh。
test-fast: engine mdcore holder agentd
	scripts/test-parallel.sh "$(SCHEME)" "$(DESTINATION)" "$(TEST_WORKERS)" \
		-project "$(PROJECT)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 仅跑 macOS 常规单测（uTermUnit.xctestplan：跳过依赖 UTERM_* 环境变量的探针/真机/截图套件）。
test-unit: engine mdcore holder agentd
	scripts/test-parallel.sh "$(SCHEME)" "$(DESTINATION)" "$(TEST_WORKERS)" \
		-project "$(PROJECT)" \
		-testPlan uTermUnit \
		-configuration "$(TEST_CONFIGURATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 按需跑 macOS 探针/压测/截图/真机套件（uTermProbes.xctestplan，配合对应 TEST_RUNNER_UTERM_* 环境变量）。
test-probes: engine mdcore holder agentd
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-testPlan uTermProbes \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS) \
		test

# 全量放到配对的算力 Mac 上跑，失败的回本机串行复核；本机可以同时打包（另开一个终端 make export-app）。
test-dock: engine mdcore holder agentd
	scripts/test-dock.sh "$(SCHEME)" "$(DESTINATION)" "$(DOCK_TEST_WORKERS)" \
		-project "$(PROJECT)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 起一个真实的 uterm-relay 跑经它的端到端用例。中继自身的测试：cd relay && GOWORK=off go test ./...
test-relay-e2e: engine mdcore holder
	scripts/test-relay-e2e.sh \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 参考 Provider（provider-testserver/，Go，只用于测试）的自测：控制面、通道、链路与四种走法。
test-provider-server:
	cd provider-testserver && GOWORK=off go vet ./... && GOWORK=off go test -race -count=1 ./...

# 起参考 Provider 与一台 uterm-relay，按网关 / tcp / relay-ws / relay-uterm / ice / renew 六种配置逐一跑
# Mac 的互通用例（链路、通道、入口、命令行）；UTERM_PROVIDER_E2E_MOBILE=1 时另跑 iOS 的入口用例。
test-provider-e2e: engine mdcore holder
	UTERM_PROVIDER_E2E_DERIVED_DATA="$(DERIVED_DATA)" UTERM_PROVIDER_E2E_PROJECT="$(PROJECT)" \
	UTERM_PROVIDER_E2E_MOBILE_DESTINATION="$${UTERM_PROVIDER_E2E_MOBILE_DESTINATION:-$(MOBILE_DESTINATION)}" \
	scripts/test-provider-e2e.sh \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

test-weak-network: engine mdcore holder agentd
	scripts/test-weak-network.sh \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

test-network-lab: engine mdcore holder agentd
	scripts/test-network-lab.sh \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 中继打包：交叉编译两个架构 + SHA256SUMS + latest.json + install.sh，放进 build/relay/，整个目录传到任意静态
# 下载地址即可（UTERM_RELAY_BASE_URL 指向它）。版本取 relay/cmd/uterm-relay/main.go 的 version。
RELAY_VERSION := $(shell sed -n 's/^const version = "\(.*\)"/\1/p' relay/cmd/uterm-relay/main.go)
RELAY_DIST := build/relay

relay-dist:
	@test -n "$(RELAY_VERSION)" || { echo "relay version not found in relay/cmd/uterm-relay/main.go" >&2; exit 1; }
	cd relay && GOWORK=off go test ./... && bash scripts/install.test.sh
	rm -rf "$(RELAY_DIST)" && mkdir -p "$(RELAY_DIST)/$(RELAY_VERSION)"
	for arch in amd64 arm64; do \
		(cd relay && GOWORK=off GOOS=linux GOARCH=$$arch CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' \
			-o "../$(RELAY_DIST)/$(RELAY_VERSION)/uterm-relay-linux-$$arch" ./cmd/uterm-relay) || exit 1; \
	done
	cd "$(RELAY_DIST)/$(RELAY_VERSION)" && shasum -a 256 uterm-relay-linux-* > SHA256SUMS
	printf '{ "version": "%s" }\n' "$(RELAY_VERSION)" > "$(RELAY_DIST)/latest.json"
	@# 发布地址写进安装脚本（UTERM_RELAY_BASE_URL：放 latest.json 与各版本二进制的目录）；不给就留占位，脚本运行时要求设环境变量。
	sed 's#@RELAY_BASE_URL@#$(UTERM_RELAY_BASE_URL)#' relay/scripts/install.sh > "$(RELAY_DIST)/install.sh"
	@[ -n "$(UTERM_RELAY_BASE_URL)" ] || printf '%s\n' "note: UTERM_RELAY_BASE_URL is empty; install.sh will ask for it at run time."
	@printf '%s\n' "Built uterm-relay $(RELAY_VERSION) in $(RELAY_DIST)"

test-mobile-fast: engine mdcore holder agentd
	scripts/test-parallel.sh "$(MOBILE_SCHEME)" "$(MOBILE_DESTINATION)" "$(MOBILE_TEST_WORKERS)" \
		-project "$(PROJECT)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(MOBILE_PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 仅跑 iOS 常规单测（uTermMobileUnit.xctestplan：跳过 uTermMobileTests/Probes/ 下的 46 个探针/截图套件）。
test-mobile-unit: engine mdcore holder agentd
	scripts/test-parallel.sh "$(MOBILE_SCHEME)" "$(MOBILE_DESTINATION)" "$(MOBILE_TEST_WORKERS)" \
		-project "$(PROJECT)" \
		-testPlan uTermMobileUnit \
		-configuration "$(TEST_CONFIGURATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(MOBILE_PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)

# 按需跑 iOS 探针与截图套件（uTermMobileProbes.xctestplan）。
test-mobile-probes: engine mdcore holder agentd
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(MOBILE_SCHEME)" \
		-testPlan uTermMobileProbes \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(MOBILE_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(MOBILE_PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS) \
		test

# iOS/iPadOS：宿主是 uTermMobile.app，跑在模拟器上。测试 bundle 靠 TEST_HOST 取符号，
# Frameworks 阶段是空的（见 uTermMobileTests/README.md）。
# 不要加 CODE_SIGNING_ALLOWED=NO —— 模拟器走 ad-hoc 签名，entitlements 不挡路。
test-mobile: engine mdcore holder agentd
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(MOBILE_SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(MOBILE_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		$(MOBILE_PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS) \
		test

# 把代码里的文案合进 String Catalog，不用在 Xcode 里按 ⌘B。
# 编译器按 SWIFT_EMIT_LOC_STRINGS 给每个源文件吐 .stringsdata，Xcode 的 IDE 在构建后把它们合进
# .xcstrings——这一步 xcodebuild 不做、xcstringstool sync 会删光未翻译的键，所以用
# scripts/sync-strings.swift 自己合（格式逐字节对齐 Xcode，自测 scripts/sync-strings.test.sh）。
# 两端都要先编一遍：mac-only 文件的文案只有 uTerm 构建才产出，反之亦然；只给一端会把另一端独有的键
# 当成「代码里没了」删掉。构建产物与 make test-fast 共用 DerivedData 的 Debug，通常是增量。
STRINGS_CATALOG := uTerm/Localizable.xcstrings
SYNC_STRINGS_TOOL := $(BUILD_DIR)/tools/sync-strings
STRINGSDATA_MAC := $(DERIVED_DATA)/Build/Intermediates.noindex/uTerm.build/$(TEST_CONFIGURATION)/uTerm.build/Objects-normal
# 只编进辅助进程的源码（uTermShellAgent/ShellAgentServer.swift 等）里的文案主程序的构建抽不到，它们各自的也要给。
STRINGSDATA_MAC_HELPERS := $(foreach t,uTermRemoteHost uTermShellAgent,$(DERIVED_DATA)/Build/Intermediates.noindex/uTerm.build/$(TEST_CONFIGURATION)/$(t).build/Objects-normal)
STRINGSDATA_ARGS = $(foreach d,$(STRINGSDATA_MAC) $(STRINGSDATA_MAC_HELPERS) $(STRINGSDATA_MOBILE),--stringsdata-dir "$(d)")
STRINGSDATA_MOBILE := $(DERIVED_DATA)/Build/Intermediates.noindex/uTerm.build/$(TEST_CONFIGURATION)-iphonesimulator/$(MOBILE_SCHEME).build/Objects-normal

$(SYNC_STRINGS_TOOL): scripts/sync-strings.swift
	mkdir -p "$(dir $@)"
	swiftc -O -o "$@" "$<"

sync-strings-build: engine mdcore holder agentd
	xcodebuild build -quiet \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)
	xcodebuild build -quiet \
		-project "$(PROJECT)" \
		-scheme "$(MOBILE_SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "generic/platform=iOS Simulator" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		$(MOBILE_PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS) \
		ARCHS=arm64

sync-strings: sync-strings-build $(SYNC_STRINGS_TOOL)
	"$(SYNC_STRINGS_TOOL)" --catalog "$(STRINGS_CATALOG)" $(STRINGSDATA_ARGS)

# 只核不写：目录落后于代码时非零退出（给 CI / 发版前自检用）。
check-strings: sync-strings-build $(SYNC_STRINGS_TOOL)
	"$(SYNC_STRINGS_TOOL)" --catalog "$(STRINGS_CATALOG)" --check $(STRINGSDATA_ARGS)

# 目录里每个要翻译的键都带齐 17 种目标语言（见 scripts/translations.py TARGET_LANGS），格式占位与原文一致。
# 不用编译；新键先 `make sync-strings` 进目录，再按脚本说明翻译、merge。
check-translations:
	python3 -I scripts/translations.py check --catalog "$(STRINGS_CATALOG)"
	bash scripts/translations.test.sh
	bash scripts/subset-strings.test.sh

# 命令行客户端的离线自测：起一个假的 Unix socket 服务端，把每个子命令跑一遍
# （请求编码 / 输出格式化 / 退出码映射）。不需要 Xcode，也不需要 uTerm 在跑。
build-utermctl:
	python3 -B scripts/build-utermctl.py

check-cli:
	python3 -B scripts/build-utermctl.py --check
	python3 -B scripts/utermctl --help >/dev/null
	python3 -B scripts/utermctl-selftest.py
	python3 -B scripts/uterm-console-bridge-selftest.py

# agentd 给的每一项（事件、字段、请求）App 接没接，都要登记在 scripts/agentd/coverage.json。
check-agentd:
	python3 -I scripts/check-agentd-coverage.py

# 构建 / 同步 / 版本 / schema 辅助脚本的离线自测（全离线，不依赖 Xcode 工程构建）。
check-scripts:
	bash scripts/bump-version.test.sh
	bash scripts/check-cloudkit-schema.test.sh
	bash scripts/check-cloudkit-link.test.sh
	python3 -B scripts/check-agentd-coverage-selftest.py
	bash scripts/fetch-ghostty-engine.test.sh
	bash scripts/fetch-mdcore.test.sh
	bash scripts/build-ghostty-engine.test.sh
	bash scripts/sync-strings.test.sh
	bash scripts/uterm-open.test.sh
	bash scripts/test-scanner-serialization.sh

# 技能构建产物闸：app 包内 Resources/Skills/ 下的文档（SKILL.md 与 references）与两份 utermctl 必须与仓库文件
# 逐字节一致（构建阶段「Copy utermctl CLI and Skills」没漏、没坏），外加安装 / 自动对齐的
# 行为测试 —— 只有这两个测试类挡着。发版前跑一次（release skill 已接进去）。
check-skills: check-cli engine mdcore holder agentd
	xcodebuild build-for-testing \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS)
	xcodebuild test-without-building \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		-only-testing:uTermTests/SkillDefinitionTests \
		-only-testing:uTermTests/SkillInstallerTests

# 界面画廊（uTermTests/Support/UICatalog）：每个窗口 / 状态浅深各一张 PNG + manifest.json，再拼成 index.html。
# 只在这里跑，不进 make test / test-fast。测试宿主带沙盒、写不进仓库：图挂成 XCTest 附件，
# 跑完由 ui-gallery.py collect 从 xcresult 里导出。发 Artifact：加 GALLERY_ARTIFACT=<目录>，见脚本头注释。
# 改动前后对比：先 `cp -R build/ui-gallery/latest build/ui-gallery/before`，改完再
# `make gallery && make gallery-diff GALLERY_BEFORE=build/ui-gallery/before`。
GALLERY_DIR ?= $(BUILD_DIR)/ui-gallery/latest
GALLERY_RESULT := $(BUILD_DIR)/ui-gallery/run.xcresult
GALLERY_FILTER ?=
GALLERY_ARTIFACT ?=
gallery: engine mdcore holder agentd
	rm -rf "$(GALLERY_DIR)" "$(GALLERY_RESULT)" && mkdir -p "$(GALLERY_DIR)"
	xcodebuild build-for-testing \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		$(PACKAGE_ARGS) \
		$(XCODE_CACHE_ARGS) \
		-quiet
	TEST_RUNNER_UI_GALLERY_OUT="$(abspath $(GALLERY_DIR))" TEST_RUNNER_UI_GALLERY_FILTER="$(GALLERY_FILTER)" \
	xcodebuild test-without-building \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(TEST_CONFIGURATION)" \
		-destination "$(DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" $(BUILD_NUMBER_ARG) \
		-enableCodeCoverage NO \
		-resultBundlePath "$(GALLERY_RESULT)" \
		-only-testing:uTermTests/UICatalogSnapshotTests \
		| grep -E '\[ui-gallery\]|error:|Test Case' || true
	python3 scripts/ui-gallery.py collect "$(GALLERY_RESULT)" "$(GALLERY_DIR)"
	python3 scripts/ui-gallery.py build "$(GALLERY_DIR)" $(if $(GALLERY_ARTIFACT),--artifact "$(GALLERY_ARTIFACT)")

gallery-diff:
	@[ -n "$(GALLERY_BEFORE)" ] || { echo 'Usage: make gallery-diff GALLERY_BEFORE=build/ui-gallery/before' >&2; exit 1; }
	python3 scripts/ui-gallery.py diff "$(GALLERY_BEFORE)" "$(GALLERY_DIR)"

clean:
	rm -rf "$(BUILD_DIR)"

# 比对 SwiftData @Model 与已部署的 CloudKit schema（发版前必跑，见 scripts/check-cloudkit-schema.py 头注释）。
# 需要 CloudKit Management Token：xcrun cktool save-token --type management
#
# ChatSession / ChatMessageRecord 这两个 @Model 已搬进 uAppKit 的 AgentKit，不在本仓库源码树里。
# 脚本只扫给它的根，漏掉这一个根 = 容器注册的 10 个类型里有 2 个不设防（而且恰恰是历史上漂得最多的
# 两个），所以这里把 SPM checkout 一并喂进去；找不到 checkout 就**报错退出**，不做「少扫两个类型也算过」
# 的降级——硬门宁可吵也不要假绿。
CLOUDKIT_AGENTKIT_ROOT ?= $(firstword $(wildcard \
	$(BUILD_DIR)/DerivedData/SourcePackages/checkouts/uAppKit/Sources/AgentKit \
	$(HOME)/Library/Developer/Xcode/DerivedData/uTerm-*/SourcePackages/checkouts/uAppKit/Sources/AgentKit))

check-cloudkit-schema:
	@if [ -z "$(CLOUDKIT_AGENTKIT_ROOT)" ]; then \
		echo "error: 找不到 uAppKit 的 AgentKit 源码（ChatSession / ChatMessageRecord 在那里）。"; \
		echo "       先构建一次让 SwiftPM 拉下 checkout，或显式传："; \
		echo "       make check-cloudkit-schema CLOUDKIT_AGENTKIT_ROOT=/path/to/uAppKit/Sources/AgentKit"; \
		exit 2; \
	fi
	python3 scripts/check-cloudkit-schema.py --team-id "$(TEAM_ID)" \
		--source-root uTerm --source-root uTermMobile \
		--source-root "$(CLOUDKIT_AGENTKIT_ROOT)"

install: build
	test -d "$(APP_PATH)"
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALLED_APP)"
	cp -R "$(APP_PATH)" "$(INSTALLED_APP)"
	"$(LSREGISTER)" -f "$(INSTALLED_APP)"
	@printf '%s\n' "Installed: $(INSTALLED_APP)"

# iOS 的 tag 前缀是 mobile-v，与 macOS 的 v<VERSION> 分开（两套版本号会撞车）。
# Tags are always annotated (`git tag -a … -m`). A bare `git tag` breaks under the
# user's global `tag.gpgsign = true`: git then insists on a tag message, aborts
# with "no tag message?", and the old recipe still printed "Created tag …" and
# exited 0, so the later `git push origin <tag>` failed with "src refspec … does
# not match any" (hit on 2026-09-11 releasing uTermMobile 1.1.0). Override the
# message with TAG_MESSAGE="…"; the default is "release <tag>".
TAG_MESSAGE ?=

tag-mobile:
	@t="mobile-v$(MOBILE_VERSION)"; m="$(TAG_MESSAGE)"; [ -n "$$m" ] || m="release $$t"; \
	if git rev-parse "$$t" >/dev/null 2>&1; then \
		printf '%s\n' "Tag $$t already exists, skipping."; \
	else \
		git tag -a "$$t" -m "$$m" || exit 1; \
		printf '%s\n' "Created tag $$t. Push with: git push origin $$t"; \
	fi

tag:
	@t="v$(VERSION)"; m="$(TAG_MESSAGE)"; [ -n "$$m" ] || m="release $$t"; \
	if git rev-parse "$$t" >/dev/null 2>&1; then \
		printf '%s\n' "Tag $$t already exists, skipping."; \
	else \
		git tag -a "$$t" -m "$$m" || exit 1; \
		printf '%s\n' "Created tag $$t. Push with: git push origin $$t"; \
	fi

# 发版目标（archive / dmg / notarize / release / release-mobile / appcast / publish …）在 internal/release.mk，只有维护者有。
-include internal/release.mk
