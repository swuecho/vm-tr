BIN=.build/release/vm-tr

.PHONY: all build test test-cli dist clean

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

test-cli: build
	@TMP=$$(mktemp -d /tmp/vmtr-cli-test.XXXXXX); \
	trap "rm -rf $$TMP" EXIT; \
	$(BIN) --version; \
	$(BIN) init "$$TMP/a.vmtr" --size 64M; \
	$(BIN) status "$$TMP/a.vmtr"; \
	$(BIN) mark "$$TMP/a.vmtr" v1; \
	$(BIN) branch "$$TMP/a.vmtr" "$$TMP/b.vmtr" v1; \
	$(BIN) roots "$$TMP/b.vmtr"; \
	$(BIN) fsck "$$TMP/a.vmtr"; \
	$(BIN) fsck "$$TMP/b.vmtr"; \
	$(BIN) gc "$$TMP/a.vmtr"; \
	echo "CLI smoke tests passed!"

dist:
	./scripts/package-release.sh

clean:
	swift package clean
	rm -rf .build dist
