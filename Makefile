.PHONY: build test verify run install package

APP := build/Cage Lite.app

build:
	./scripts/build-app.sh

test:
	cd core && go test -race ./... && go vet ./...

verify: test build
	codesign --verify --deep --strict "$(APP)"
	"$(APP)/Contents/MacOS/CageLite" --self-test

run: build
	open "$(APP)"

install: verify
	./scripts/install.sh

package: verify
	ditto -c -k --keepParent "$(APP)" "build/Cage-Lite-macOS-$(shell uname -m).zip"

.PHONY: system-check system-signed install-system

system-check: verify
	./scripts/build-system.sh local

system-signed: verify
	./scripts/build-system.sh signed

install-system: system-signed
	./scripts/install.sh "build/DevSystem/Build/Products/Release/Cage Lite.app"

.PHONY: system-local-test
system-local-test: system-check
	xcrun clang -Wall -Wextra -Werror system/Tests/audit.c -o build/system/test-audit
	build/system/check-policy --local --audit
