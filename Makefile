APP_NAME := BetterGestures
APP_BUILD_DIR ?= build.noindex
BUILD_APP := $(APP_BUILD_DIR)/$(APP_NAME).app
INSTALL_DIR ?= $(HOME)/Applications
INSTALLED_APP := $(INSTALL_DIR)/$(APP_NAME).app
SUBSYSTEM := dev.ozberk.BetterGestures

.PHONY: app verify verify-build install install-built rollback run settings debug logs test test-tools test-packaging clean stop strings release

# build and sign the .app (build.noindex/BetterGestures.app; .noindex keeps spotlight from listing it)
app:
	APP_BUILD_DIR="$(APP_BUILD_DIR)" ./Support/build-app.sh

# Full verification includes a real launch. Restart a daily listener only on explicit request.
verify:
	APP_BUILD_DIR="$(APP_BUILD_DIR)" VERIFY_RESTART_DAILY="$(VERIFY_RESTART_DAILY)" zsh Support/verify-build.zsh

# Headless checks never open an application or issue the desktop PASS marker.
verify-build:
	APP_BUILD_DIR="$(APP_BUILD_DIR)" zsh Support/verify-build.zsh --build-only

# Keep the installation path stable. A running copy is never killed to install an update.
install: app
	xcrun swift Support/publish-app.swift "$(BUILD_APP)" "$(INSTALLED_APP)"

# Install a previously built or unzipped app, including a verified rollback archive.
install-built:
	xcrun swift Support/publish-app.swift "$(BUILD_APP)" "$(INSTALLED_APP)"

rollback:
	xcrun swift Support/publish-app.swift --rollback "$(INSTALLED_APP)"

# start the installed app normally (the accessibility permission belongs to this app).
run: install
	open "$(INSTALLED_APP)"

# install and start with the settings window open.
settings: install
	open "$(INSTALLED_APP)" --args --settings

# LaunchServices arbitrates simultaneous launches; never exec a second copy of the listener.
debug: install
	xcrun swift Support/publish-app.swift --check-debug "$(INSTALLED_APP)"
	open -W --stdout /dev/stdout --stderr /dev/stderr "$(INSTALLED_APP)" --args --debug

# follow the logs of an app started with `open`.
logs:
	log stream --level info --style compact --predicate 'subsystem == "$(SUBSYSTEM)"'

test:
	swift test
	node --test Tests/Userscripts/bilibili-recommendation-command-click.test.mjs
	@set -e; fixture=$$(mktemp -d); trap 'rm -rf "$$fixture"' EXIT; \
	    xcrun clang -fblocks -I Sources/MultitouchBridge/include Tests/MultitouchBridge/bridge-tests.c \
	        -framework CoreFoundation -framework IOKit -o "$$fixture/bridge-tests"; "$$fixture/bridge-tests"

test-tools:
	@set -e; fixture=$$(mktemp -d); trap 'rm -rf "$$fixture"' EXIT; \
	    xcrun swiftc -swift-version 6 -parse-as-library -DSTARTUP_TESTS Support/StartupAcceptance.swift \
	        Tests/Packaging/StartupAcceptanceTests.swift -o "$$fixture/startup-tests"; "$$fixture/startup-tests"
	zsh Tests/Packaging/settings-acceptance.zsh
	zsh Tests/FocusAcceptance/runner-tests.zsh
	ruby Tests/FocusAcceptance/build-tests.rb
	ruby Tests/QuickLookAcceptance/build-tests.rb
	ruby Tests/RestoreCloseAcceptance/runner-tests.rb

test-packaging: test-tools
	zsh Tests/Packaging/package-update-tests.zsh
	zsh Tests/Packaging/verification-inputs.zsh

# universal, developer id signed, notarized zip in build.noindex/ for a github release (see Support/release.sh).
release:
	./Support/release.sh

# add ui strings from the code to Support/Localizable.xcstrings (new keys in, stale ones marked).
# translate them in xcode or by editing the json.
strings:
	@set -e; work=$$(mktemp -d); trap 'rm -rf "$$work"' EXIT; \
	    mkdir "$$work/strings"; \
	    swift build --build-system native --scratch-path "$$work/build" --product "$(APP_NAME)" \
	        -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$$work/strings"; \
	    set -- "$$work"/strings/*.stringsdata; test -f "$$1"; \
	    xcrun xcstringstool sync Support/Localizable.xcstrings --stringsdata "$$@"

stop:
	xcrun swift Support/publish-app.swift --quit "$(INSTALLED_APP)"

clean:
	./Support/clean-build.sh
