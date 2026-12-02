.PHONY: build test approval-crypto bundle verify install clean channel-isolation-test zsh-shim-test

VERSION ?= 1.0.0
BUILD ?= 1
DISTRIBUTION ?= 0
RUST_WORKSPACES ?= 0
CODESIGN_IDENTITY ?= $(shell if [ "$(DISTRIBUTION)" = "1" ]; then pattern='Developer ID Application'; else pattern='Apple Development'; fi; security find-identity -v -p codesigning 2>/dev/null | awk -F '"' -v pattern="$$pattern" '$$0 ~ pattern {print $$2; exit}')
APP_BUNDLE := dist/myterm.app
INSTALL_BUNDLE ?= $(if $(wildcard /Applications/myterm.app),/Applications/myterm.app,$(HOME)/Applications/myterm.app)

build: approval-crypto
	swift build --product MyTerm --configuration release -Xswiftc -DMYTERM_PRODUCTION

test: approval-crypto
	swift test --parallel

approval-crypto:
	python3 -B Vendor/MyTermApproval/prepare.py --swift-host

channel-isolation-test:
	bash script/channel_isolation_test.sh

zsh-shim-test:
	bash script/zsh_shim_test.sh

bundle:
	MYTERM_VERSION="$(VERSION)" \
	MYTERM_BUILD="$(BUILD)" \
	MYTERM_DISTRIBUTION="$(DISTRIBUTION)" \
	MYTERM_SHIP_RUST_WORKSPACES="$(RUST_WORKSPACES)" \
	CODESIGN_IDENTITY="$(CODESIGN_IDENTITY)" \
	./script/build_and_run.sh --prod --bundle

verify: bundle
	codesign --verify --deep --strict --verbose=2 $(APP_BUNDLE)
	plutil -lint $(APP_BUNDLE)/Contents/Info.plist

install: bundle
	bash script/install_app.sh "$(APP_BUNDLE)" "$(INSTALL_BUNDLE)" myterm

clean:
	rm -rf .build dist
