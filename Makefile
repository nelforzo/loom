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

.PHONY: all run clean vendor cli

all: $(BIN)

$(MBE):
	@mkdir -p $(VENDOR)
	@test -d $(VENDOR)/.git || git clone --depth 1 https://github.com/srcejon/mbevocoder.git $(VENDOR)
	cmake -S $(VENDOR) -B $(VENDOR)/build -DCMAKE_BUILD_TYPE=Release \
	      -DMBEVOCODER_BUILD_TOOLS=OFF -DMBEVOCODER_BUILD_TESTS=OFF >/dev/null
	cmake --build $(VENDOR)/build --target mbevocoder -j8 >/dev/null

%.o: %.cpp
	clang++ $(CXXFLAGS) -c $< -o $@

$(BIN): $(CORE_OBJ) $(MBE) app/main.swift app/Directory.swift app/bridge.h app/Info.plist
	@mkdir -p $(APP)/Contents/MacOS
	cp app/Info.plist $(APP)/Contents/Info.plist
	swiftc -O -import-objc-header app/bridge.h \
	    app/main.swift app/Directory.swift $(CORE_OBJ) $(MBE) \
	    -framework AppKit -framework AudioToolbox -lc++ -o $(BIN)

run: all
	open $(APP)

# CLI harness, same engine as the app
CLI_SRC := tools/ysf_rx.cpp $(CORE_SRC)
cli: $(MBE)
	clang++ $(CXXFLAGS) $(CLI_SRC) $(MBE) -framework AudioToolbox -o ysf_rx

clean:
	rm -f $(CORE_OBJ) $(BIN) ysf_rx
	rm -rf $(APP)
