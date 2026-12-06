# StringsX menu-bar app (local, non-distributed).
APP      := StringsX.app
BIN      := $(APP)/Contents/MacOS/StringsX
VENDOR   := artifacts/vendor/mbevocoder
MBE      := $(VENDOR)/build/libmbevocoder.a
CXXFLAGS := -std=c++17 -O2 -I $(VENDOR)/include -I $(VENDOR)/build/include \
            -I third_party/ysf -I tools -I app
CORE_SRC := app/engine.cpp app/ysfcore.cpp tools/ysf_dn.cpp \
            third_party/ysf/YSFConvolution.cpp third_party/ysf/Golay24128.cpp \
            third_party/ysf/CRCenc.cpp third_party/ysf/YSFFICH.cpp
CORE_OBJ := $(CORE_SRC:.cpp=.o)
ICONSET  := build/AppIcon.iconset
ICON     := build/AppIcon.icns

.PHONY: all run clean cli

all: $(BIN)

$(MBE):
	@mkdir -p $(VENDOR)
	@test -d $(VENDOR)/.git || git clone --depth 1 https://github.com/srcejon/mbevocoder.git $(VENDOR)
	cmake -S $(VENDOR) -B $(VENDOR)/build -DCMAKE_BUILD_TYPE=Release \
	      -DMBEVOCODER_BUILD_TOOLS=OFF -DMBEVOCODER_BUILD_TESTS=OFF >/dev/null
	cmake --build $(VENDOR)/build --target mbevocoder -j8 >/dev/null

%.o: %.cpp
	clang++ $(CXXFLAGS) -c $< -o $@

$(ICON): stringsx_glass.png
	@rm -rf $(ICONSET)
	@mkdir -p $(ICONSET)
	@for s in 16 32 128 256 512; do \
	    sips -s format png -z $$s $$s $< --out $(ICONSET)/icon_$${s}x$${s}.png >/dev/null; \
	    sips -s format png -z $$((s * 2)) $$((s * 2)) $< --out $(ICONSET)/icon_$${s}x$${s}@2x.png >/dev/null; \
	done
	@iconutil -c icns $(ICONSET) -o $@

SWIFT_SRC := app/main.swift app/Directory.swift app/Data.swift app/Session.swift \
             app/Settings.swift app/Peanut.swift app/Favorites.swift \
             app/RemoteServer.swift app/RemoteWindow.swift
WEB_SRC := $(wildcard app/web/*)

$(BIN): $(CORE_OBJ) $(MBE) $(SWIFT_SRC) $(WEB_SRC) app/bridge.h app/Info.plist $(ICON)
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp app/Info.plist $(APP)/Contents/Info.plist
	cp $(ICON) $(APP)/Contents/Resources/AppIcon.icns
	@rm -rf $(APP)/Contents/Resources/remote
	@cp -R app/web $(APP)/Contents/Resources/remote
	swiftc -O -import-objc-header app/bridge.h \
	    $(SWIFT_SRC) $(CORE_OBJ) $(MBE) \
	    -framework AppKit -framework AudioToolbox -framework Network -framework CoreImage \
	    -lc++ -o $(BIN)

run: all
	open $(APP)

# CLI harness, same engine as the app
CLI_SRC := tools/ysf_rx.cpp $(CORE_SRC)
cli: $(MBE)
	clang++ $(CXXFLAGS) $(CLI_SRC) $(MBE) -framework AudioToolbox -o ysf_rx

clean:
	rm -f $(CORE_OBJ) $(BIN) ysf_rx
	rm -rf $(APP)
