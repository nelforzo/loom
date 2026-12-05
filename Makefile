# StringsX menu-bar app (local, non-distributed).
APP      := StringsX.app
BIN      := $(APP)/Contents/MacOS/StringsX
VENDOR   := artifacts/vendor/mbevocoder
MBE      := $(VENDOR)/build/libmbevocoder.a
SHERPA   := artifacts/vendor/sherpa-onnx
SHERPA_LIB := $(SHERPA)/lib/libsherpa-onnx-c-api.dylib
SHERPA_HDR := $(SHERPA)/include/sherpa-onnx/c-api/c-api.h
SHERPA_VERSION := 2.0.3
CXXFLAGS := -std=c++17 -O2 -I $(VENDOR)/include -I $(VENDOR)/build/include \
            -I $(SHERPA)/include -I third_party/ysf -I tools -I app
CORE_SRC := app/engine.cpp app/ysfcore.cpp tools/ysf_dn.cpp \
            third_party/ysf/YSFConvolution.cpp third_party/ysf/Golay24128.cpp \
            third_party/ysf/CRCenc.cpp third_party/ysf/YSFFICH.cpp
CORE_OBJ := $(CORE_SRC:.cpp=.o)
SUBTITLE_OBJ := app/subtitles_asr.o
ICONSET  := build/AppIcon.iconset
ICON     := build/AppIcon.icns

.PHONY: all run clean vendor cli subtitles-model

all: $(BIN)

$(SHERPA_LIB):
	@mkdir -p $(SHERPA)
	@curl -fsSL "https://github.com/k2-fsa/sherpa-onnx/releases/download/v$(SHERPA_VERSION)/sherpa-onnx-v$(SHERPA_VERSION)-osx-arm64-shared-lib.tar.bz2" -o $(SHERPA)/lib.tar.bz2
	@tar -xjf $(SHERPA)/lib.tar.bz2 -C $(SHERPA) --strip-components=1
	@rm -f $(SHERPA)/lib.tar.bz2

$(SHERPA_HDR):
	@mkdir -p $(dir $(SHERPA_HDR))
	@curl -fsSL "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v$(SHERPA_VERSION)/sherpa-onnx/c-api/c-api.h" -o $@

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
             app/Settings.swift app/Peanut.swift app/Favorites.swift app/Subtitles.swift

$(BIN): $(CORE_OBJ) $(SUBTITLE_OBJ) $(MBE) $(SHERPA_LIB) $(SHERPA_HDR) \
       $(SWIFT_SRC) app/bridge.h app/Info.plist $(ICON)
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources $(APP)/Contents/Frameworks
	cp app/Info.plist $(APP)/Contents/Info.plist
	cp $(ICON) $(APP)/Contents/Resources/AppIcon.icns
	cp $(SHERPA)/lib/libsherpa-onnx-c-api.dylib $(SHERPA)/lib/libonnxruntime.dylib \
	   $(APP)/Contents/Frameworks/
	swiftc -O -import-objc-header app/bridge.h \
	    $(SWIFT_SRC) $(CORE_OBJ) $(SUBTITLE_OBJ) $(MBE) \
	    -L $(SHERPA)/lib -lsherpa-onnx-c-api \
	    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
	    -framework AppKit -framework AudioToolbox -lc++ -o $(BIN)

run: all
	open $(APP)

# CLI harness, same engine as the app
CLI_SRC := tools/ysf_rx.cpp $(CORE_SRC)
cli: $(MBE)
	clang++ $(CXXFLAGS) $(CLI_SRC) $(MBE) -framework AudioToolbox -o ysf_rx

subtitles-model:
	tools/fetch_subtitle_model.sh

clean:
	rm -f $(CORE_OBJ) $(SUBTITLE_OBJ) $(BIN) ysf_rx
	rm -rf $(APP)
