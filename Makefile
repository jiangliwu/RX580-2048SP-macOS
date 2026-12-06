LILU_SDK ?= ../Lilu
KERNEL_SDK ?= ../MacKernelSDK
KEXT := build/Polaris6FDFFix.kext
BINARY := $(KEXT)/Contents/MacOS/Polaris6FDFFix

TARGET := -target x86_64-apple-macos11.0
DEFINES := -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT \
    -DPRODUCT_NAME=Polaris6FDFFix -DMODULE_VERSION=2.0.0 \
    -DMODULE_NAME=org.rx5802048sp.Polaris6FDFFix
CXXFLAGS := $(TARGET) $(DEFINES) -Os -std=c++17 -mkernel -fapple-kext \
    -fno-exceptions -fno-rtti -fno-stack-protector -fno-builtin -nostdinc \
    -I$(LILU_SDK) -I$(KERNEL_SDK)/Headers
CFLAGS := $(TARGET) $(DEFINES) -Os -std=c11 -mkernel -nostdinc \
    -fno-stack-protector -I$(KERNEL_SDK)/Headers

.PHONY: all tools clean
all: $(BINARY) $(KEXT)/Contents/Info.plist

build/Polaris6FDFFix.o: Polaris6FDFFix.cpp
	@mkdir -p build
	xcrun clang++ $(CXXFLAGS) -c $< -o $@

build/plugin_start.o: $(LILU_SDK)/Library/plugin_start.cpp
	@mkdir -p build
	xcrun clang++ $(CXXFLAGS) -c $< -o $@

build/kmod.o: kmod.c
	@mkdir -p build
	xcrun clang $(CFLAGS) -c $< -o $@

$(BINARY): build/Polaris6FDFFix.o build/plugin_start.o build/kmod.o
	@mkdir -p $(dir $@)
	xcrun clang++ $(TARGET) -nostdlib -static -Xlinker -kext \
	    $^ -L$(KERNEL_SDK)/Library/universal -lkmodc++ -lkmod -o $@

$(KEXT)/Contents/Info.plist: Info.plist
	@mkdir -p $(dir $@)
	cp $< $@
	plutil -lint $@

tools: build/gpu_probe build/gpu_bench

build/gpu_probe: tools/gpu_probe.m
	@mkdir -p build
	xcrun clang -O2 -fobjc-arc -framework Foundation -framework IOKit -framework Metal $< -o $@

build/gpu_bench: tools/gpu_bench.mm
	@mkdir -p build
	xcrun clang++ -O2 -std=c++17 -fobjc-arc -framework Foundation -framework Metal $< -o $@

clean:
	rm -rf build
