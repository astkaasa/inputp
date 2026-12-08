BUILD ?= build
APP = $(BUILD)/FluxPinyin.app
APP_EXEC = $(APP)/Contents/MacOS/FluxPinyin
WETYPE_WORKER = $(APP)/Contents/MacOS/FluxWeTypeWorker
ENGINE_SOURCES = macos/Engine.m macos/DoubaoEngine.m macos/WeTypeEngine.m macos/Session.m
APP_SOURCES = macos/main.m macos/Update.m
HEADERS = $(wildcard macos/*.h)
LOCALIZATIONS = $(wildcard macos/*.lproj/InfoPlist.strings)
DARWIN_FLAGS = -fobjc-arc -Wall -Wextra -Werror -Imacos -mmacosx-version-min=13.0
DARWIN_LINK = -framework Foundation -framework AppKit -framework Carbon -framework CoreGraphics -framework InputMethodKit -framework Security
MACOS_ARCH_FLAGS ?=
export FLUX_UPDATE_DOWNLOAD_URL

.PHONY: test macos macos-check macos-installer macos-update-archive macos-update install-local install
test:
	python3 -m unittest discover -s tests

ifeq ($(shell uname -s),Darwin)
$(WETYPE_WORKER): macos/WeTypeWorker.mm macos/WeTypeCandidate.hpp Makefile
	mkdir -p "$(APP)/Contents/MacOS"
	xcrun clang++ $(DARWIN_FLAGS) $(MACOS_ARCH_FLAGS) -std=c++17 -framework Foundation -o "$@" $<
	codesign --force --sign - "$@"

.PHONY: FORCE
FORCE:

$(APP)/Contents/Info.plist: macos/Info.plist tools/configure_update.py FORCE
	@python3 tools/configure_update.py "$<" "$@"

$(APP_EXEC): $(WETYPE_WORKER) $(APP_SOURCES) $(APP)/Contents/Info.plist macos/PinyinMenu.pdf $(LOCALIZATIONS) $(ENGINE_SOURCES) $(HEADERS) Makefile
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp macos/PinyinMenu.pdf "$(APP)/Contents/Resources/PinyinMenu.pdf"
	$(RM) -r "$(APP)/Contents/Resources/CandidateData"
	cp -R macos/en.lproj macos/zh-Hans.lproj "$(APP)/Contents/Resources/"
	xcrun clang $(DARWIN_FLAGS) $(MACOS_ARCH_FLAGS) $(DARWIN_LINK) -Wl,-rpath,@loader_path/../Resources/Vendor/Frameworks -o "$@" $(APP_SOURCES) $(ENGINE_SOURCES)
	codesign --force --sign - "$(APP)"

macos: $(APP_EXEC)

$(BUILD)/flux-installer: macos/installer.m Makefile
	mkdir -p "$(BUILD)"
	xcrun clang $(DARWIN_FLAGS) $(MACOS_ARCH_FLAGS) -framework AppKit -framework Foundation -framework Carbon -o "$@" $<

macos-installer: $(BUILD)/flux-installer

$(BUILD)/flux-engine-check: tests/macos_engine.m $(ENGINE_SOURCES) $(HEADERS) Makefile
	mkdir -p "$(BUILD)"
	xcrun clang $(DARWIN_FLAGS) $(MACOS_ARCH_FLAGS) -framework Foundation -Wl,-rpath,@loader_path/Frameworks -o "$@" tests/macos_engine.m $(ENGINE_SOURCES)

$(BUILD)/flux-inputsource-check: tests/macos_inputsource.m macos/NativeGrid.h Makefile
	mkdir -p "$(BUILD)"
	xcrun clang $(DARWIN_FLAGS) $(MACOS_ARCH_FLAGS) -framework Foundation -framework AppKit -framework Carbon -framework CoreGraphics -framework InputMethodKit -o "$@" $<

CHECK_APP = $(BUILD)/FluxCandidateCheck.app/Contents
$(BUILD)/flux-candidate-check: tests/macos_candidates.m tests/CandidateCheck-Info.plist $(APP_SOURCES) $(ENGINE_SOURCES) $(HEADERS) Makefile
	mkdir -p "$(CHECK_APP)/MacOS" "$(CHECK_APP)/Resources"
	cp tests/CandidateCheck-Info.plist "$(CHECK_APP)/Info.plist"
	xcrun clang $(DARWIN_FLAGS) $(MACOS_ARCH_FLAGS) $(DARWIN_LINK) -o "$(CHECK_APP)/MacOS/flux-candidate-check" tests/macos_candidates.m macos/Update.m $(ENGINE_SOURCES)
	codesign --force --sign - "$(BUILD)/FluxCandidateCheck.app"
	@printf '%s\n' '#!/bin/sh' 'exec "$$(dirname "$$0")/FluxCandidateCheck.app/Contents/MacOS/flux-candidate-check" "$$@"' > "$@"
	chmod +x "$@"

macos-check: macos $(BUILD)/flux-engine-check $(BUILD)/flux-candidate-check
	plutil -lint "$(APP)/Contents/Info.plist"
	codesign --verify --strict "$(APP)"

macos-update-archive:
	$(MAKE) macos-check macos-installer BUILD="$(BUILD)/universal-update" MACOS_ARCH_FLAGS="-arch arm64 -arch x86_64"
	@set -eu; build="$(BUILD)/universal-update"; \
	for bin in "$$build/flux-installer" "$$build/FluxPinyin.app/Contents/MacOS/"*; do lipo "$$bin" -verify_arch arm64 x86_64; done; \
	tmp=$$(mktemp -d "$$build/.archive.XXXXXX"); trap 'rm -rf "$$tmp"' EXIT; \
	python3 tools/package_cores.py macos --app "$$build/FluxPinyin.app" --installer "$$build/flux-installer" \
	    --reuse-installed-cores --out "$$tmp/unsigned.zip"; \
	unzip -tq "$$tmp/unsigned.zip"; mv -f "$$tmp/unsigned.zip" "$$build/unsigned.zip"

macos-update: macos-update-archive
	@test -n "$(FLUX_UPDATE_SIGNING_KEY)" || { echo "Set FLUX_UPDATE_SIGNING_KEY to the release key path." >&2; exit 1; }
	python3 tools/sign_update.py "$(BUILD)/universal-update/unsigned.zip" "$(BUILD)/FluxPinyin-macOS-Update.zip" \
	    --info "$(BUILD)/universal-update/FluxPinyin.app/Contents/Info.plist" --key "$(FLUX_UPDATE_SIGNING_KEY)"
	shasum -a 256 "$(BUILD)/FluxPinyin-macOS-Update.zip"

install-local:
	$(MAKE) macos BUILD="$(BUILD)/local-$(shell uname -m)" MACOS_ARCH_FLAGS="-arch $(shell uname -m)"
	python3 tools/install_local.py "$(BUILD)/local-$(shell uname -m)/FluxPinyin.app" $(if $(FULL_INSTALLER),--full-installer "$(FULL_INSTALLER)")

install: macos
	./tools/install_macos.sh "$(APP)" "$(DOUBAO_ZIP)"
else
macos macos-check macos-installer macos-update-archive macos-update install-local install:
	@echo "This target requires macOS and Xcode Command Line Tools." >&2
	@exit 1
endif
