.PHONY: build debug test app clean cert check-identity

APP := .build/Bookmarker.app
BIN := .build/release
MIN_MACOS := $(shell /usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Packaging/Info.plist)

build:
	# SwiftUI selects its window toolbar behavior from the linked SDK version.
	swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker $(MIN_MACOS) -Xlinker "$$(xcrun --sdk macosx --show-sdk-version)"
	mkdir -p $(BIN)
	clang -mmacosx-version-min=$(MIN_MACOS) -fobjc-arc -framework Foundation -framework AppKit Sources/BookmarkerWriter/main.m Sources/BookmarkerWriter/Commit.m -o $(BIN)/BookmarkerWriter

debug:
	swift build -c debug
	clang -mmacosx-version-min=$(MIN_MACOS) -fobjc-arc -framework Foundation -framework AppKit Sources/BookmarkerWriter/main.m Sources/BookmarkerWriter/Commit.m -o .build/debug/BookmarkerWriter

test:
	@plugins="$$(xcode-select -p)/usr/lib/swift/host/plugins/testing"; \
	if [ -f "$$plugins/libTestingMacros.dylib" ]; then \
		swift test -Xswiftc -plugin-path -Xswiftc "$$plugins"; \
	else swift test; fi
	python3 Tests/BookmarkerWriterTests/test_writer.py

cert:
	bash scripts/make-cert.sh

check-identity:
	@bash scripts/sign-app.sh --check

app: check-identity build
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Frameworks" "$(APP)/Contents/Resources"
	cp Packaging/Bookmarker.icns Packaging/BookmarkerMenu.pdf "$(APP)/Contents/Resources/"
	cp Packaging/Info.plist "$(APP)/Contents/Info.plist"
	@if [ -z "$${BUILD_VERSION:-}" ]; then \
		version_env=$$(mktemp); trap 'rm -f "$$version_env"' EXIT; \
		GITHUB_ENV="$$version_env" GITHUB_REF_TYPE=branch bash scripts/version.sh --env-only || exit; \
		BUILD_VERSION=$$(sed -n 's/^BUILD_VERSION=//p' "$$version_env"); \
		MARKETING_VERSION=$$(sed -n 's/^MARKETING_VERSION=//p' "$$version_env"); \
	fi; \
	plutil -replace CFBundleVersion -string "$$BUILD_VERSION" "$(APP)/Contents/Info.plist" && \
	plutil -replace CFBundleShortVersionString -string "$${MARKETING_VERSION:-$$BUILD_VERSION}" "$(APP)/Contents/Info.plist"
	cp $(BIN)/Bookmarker $(BIN)/BookmarkerWriter "$(APP)/Contents/MacOS/"
	ditto "$(BIN)/Sparkle.framework" "$(APP)/Contents/Frameworks/Sparkle.framework"
	bash scripts/sign-app.sh "$(APP)"

clean:
	swift package clean
