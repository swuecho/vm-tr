BIN=.build/release/vm-tr

.PHONY: all build test clean

all: build

build:
	swift build -c release
	codesign --force --sign - --entitlements vm-tr.entitlements $(BIN)
	@echo "built & signed: $(BIN)"

test:
	cc -O2 -Wall -Wextra -ISources/CVMtr/include \
		Sources/CVMtr/vmtr_store.c Sources/CVMtr/vmtr_nbd.c Tests/test_vmtr.c \
		-lpthread -o /tmp/test_vmtr
	/tmp/test_vmtr
	rm -f /tmp/test_vmtr

clean:
	swift package clean
	rm -rf .build
