.DEFAULT_GOAL := help
.PHONY: start logs help hashcred backup-check
.PHONY: lan-start lan-status lan-stop lan-configure ios-install ios-update ios-status ios-auto ios-disable
.PHONY: mac-package mac-install mac-install-test
ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
mode ?= service

help:
	@echo "家庭 Wi-Fi    make lan-start | lan-status | lan-stop"
	@echo "Mac 客户端    make mac-package | mac-install"
	@echo "绑定 iPhone   make ios-install | ios-status | ios-update"
	@echo "自动更新       make ios-auto | ios-disable"
	@echo "make start [mode=service|middleware]"
	@echo "make logs  [mode=service|middleware]"
	@echo "校验最新备份   make backup-check"
	@echo "Default mode: service. Configuration: .env (see docs/operations/deployment.md)."

start:
	@python3 "$(ROOT)/deploy/scripts/manage.py" start --mode "$(mode)"

logs:
	@python3 "$(ROOT)/deploy/scripts/manage.py" logs --mode "$(mode)"

backup-check:
	@python3 "$(ROOT)/deploy/scripts/manage.py" backup-check

hashcred:
	cd "$(ROOT)/server" && go run ./cmd/hashcred $(ARGS)

lan-start lan-status lan-stop lan-configure:
	@python3 "$(ROOT)/deploy/scripts/home_lan.py" $(@:lan-%=%)

mac-package mac-install:
	@/bin/sh "$(ROOT)/clients/scripts/install-mac-app.sh" $(@:mac-%=%)

mac-install-test:
	@mkdir -p "$(ROOT)/.local"
	@xcrun swiftc -parse-as-library clients/MacInstaller/MacInstallation.swift clients/MacInstaller/Tests/Smoke.swift -o "$(ROOT)/.local/mac-install-test"
	@"$(ROOT)/.local/mac-install-test"

ios-install ios-update ios-status ios-auto ios-disable:
	@python3 "$(ROOT)/deploy/scripts/ios_device.py" $(@:ios-%=%)
