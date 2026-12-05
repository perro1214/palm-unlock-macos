CC            := clang
SWIFTC        := swiftc
PREFIX        := $(shell brew --prefix libusb 2>/dev/null || echo /opt/homebrew)
CFLAGS        := -Wall -Wextra -O2 -fPIC -I$(PREFIX)/include
LDFLAGS       := -L$(PREFIX)/lib -lusb-1.0 -lz -lm
LIBUSB_STATIC := $(PREFIX)/lib/libusb-1.0.a

APP_BUNDLE    := PalmUnlock.app
APP_BIN       := $(APP_BUNDLE)/Contents/MacOS/PalmUnlock
APP_SRCS      := app/KeychainStore.swift app/LockScreenMonitor.swift app/PasswordInjector.swift \
                 app/PalmScanner.swift app/AppDelegate.swift app/main.swift
APP_BRIDGE    := app/PalmUnlock-Bridging-Header.h
APP_ID        := local.zyoumyaku.PalmUnlock

# Optional: set SIGN_ID="PalmUnlock Local Sign" (a local self-signed Code Signing cert
# in Keychain Access) so macOS Keychain ACL and Accessibility permissions persist across rebuilds.
SIGN_ID       ?= -

.PHONY: all app clean install-app

all: palm_auth $(APP_BUNDLE)

app: $(APP_BUNDLE)

palm_auth: palm_usb.o palm_vein.o palm_auth.o
	$(CC) $^ -o $@ $(LDFLAGS)

$(APP_BUNDLE): palm_usb.o palm_vein.o kc_helper.o $(APP_SRCS) $(APP_BRIDGE) app/Info.plist
	mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Resources
	cp app/Info.plist $(APP_BUNDLE)/Contents/Info.plist
	$(SWIFTC) -O -import-objc-header $(APP_BRIDGE) -I$(PREFIX)/include \
		$(APP_SRCS) palm_usb.o palm_vein.o kc_helper.o $(LIBUSB_STATIC) \
		-lm -lobjc \
		-framework AppKit -framework CoreGraphics -framework ApplicationServices \
		-framework Security -framework IOKit -framework CoreFoundation \
		-o $(APP_BIN)
	codesign --force --deep --sign "$(SIGN_ID)" --identifier $(APP_ID) $(APP_BUNDLE)

install-app: $(APP_BUNDLE)
	rm -rf /Applications/$(APP_BUNDLE)
	cp -R $(APP_BUNDLE) /Applications/$(APP_BUNDLE)
	codesign --force --deep --sign "$(SIGN_ID)" --identifier $(APP_ID) /Applications/$(APP_BUNDLE)
	@echo "Installed /Applications/$(APP_BUNDLE) (signed with: $(SIGN_ID))."

kc_helper.o: app/kc_helper.c
	$(CC) $(CFLAGS) -c $< -o $@

palm_usb.o: palm_usb.c palm_usb.h
	$(CC) $(CFLAGS) -c $< -o $@

palm_vein.o: palm_vein.c palm_vein.h
	$(CC) $(CFLAGS) -c $< -o $@

palm_auth.o: palm_auth.c palm_usb.h palm_vein.h
	$(CC) $(CFLAGS) -c $< -o $@

clean:
	rm -rf *.o palm_auth $(APP_BUNDLE)
