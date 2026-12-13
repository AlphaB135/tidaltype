.PHONY: build test app spike wordlists verify-app clean

SWIFT := swift

build:
	$(SWIFT) build

test:
	$(SWIFT) test

app:
	@if [ -n "$$CODESIGN_IDENTITY" ] || security find-identity -v -p codesigning 2>/dev/null | grep -q '"TidalType Dev"'; then \
		./scripts/bundle.sh; \
	else \
		./scripts/bundle.sh --dev; \
	fi

spike:
	$(SWIFT) run LiveSpikeCLI

wordlists:
	./scripts/fetch-wordlists.sh

verify-app: app
	plutil -lint build/TidalType.app/Contents/Info.plist
	codesign --verify --deep --strict --verbose=2 build/TidalType.app
	codesign -d --entitlements - build/TidalType.app
	test -f build/TidalType.app/Contents/Resources/Wordlists/words_th.txt
	test -f build/TidalType.app/Contents/Resources/Wordlists/words_en.txt
	test -f build/TidalType.app/Contents/Resources/Wordlists/prefix.en.txt
	test -f build/TidalType.app/Contents/Resources/Wordlists/LICENSES.md
	test -f build/TidalType.app/Contents/Resources/Wordlists/LICENSE-PyThaiNLP-Apache-2.0.txt
	test -f build/TidalType.app/Contents/Resources/AppIcon.icns
	test -f build/TidalType.app/Contents/Resources/Icons/MenuBar/MenuBarIdle@2x.png
	test -f build/TidalType.app/Contents/Resources/Icons/MenuBar/MenuBarListening@2x.png
	test -f build/TidalType.app/Contents/Resources/Icons/MenuBar/MenuBarDisabled@2x.png
	otool -L build/TidalType.app/Contents/MacOS/TidalTypeApp

clean:
	$(SWIFT) package clean
	rm -rf build .build
