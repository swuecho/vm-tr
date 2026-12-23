BIN=.build/release/vm-tr

.PHONY: all build app test test-cli test-pull test-boot dist clean

all: build

build:
	swift build -c release
	codesign --force --sign - --entitlements vm-tr.entitlements $(BIN)
	@echo "built & signed: $(BIN)"

app:
	./scripts/make-app.sh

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
	if $(BIN) run --headless 2>/dev/null; then echo "bad run options were accepted"; exit 1; fi; \
	if $(BIN) run --disk "$$TMP/none.raw" 2>/dev/null; then echo "bad run options were accepted"; exit 1; fi; \
	if $(BIN) run "$$TMP/a.vmtr" --mac nonsense 2>/dev/null; then echo "bad run options were accepted"; exit 1; fi; \
	$(BIN) ui "$$TMP" --port 7979 --no-open > "$$TMP/ui.log" & UI=$$!; \
	for i in 1 2 3 4 5 6 7 8 9 10; do grep -q '#' "$$TMP/ui.log" && break; sleep 0.2; done; \
	TOKEN=$$(sed -n 's/.*#//p' "$$TMP/ui.log"); API=http://127.0.0.1:7979/api/vms; \
	OK=$$(curl -s -H "X-VMTR-Token: $$TOKEN" $$API | grep -c '"name":"a.vmtr"'); \
	DENIED=$$(curl -s -o /dev/null -w '%{http_code}' $$API); \
	REBOUND=$$(curl -s -o /dev/null -w '%{http_code}' -H "X-VMTR-Token: $$TOKEN" -H 'Host: example.test' $$API); \
	kill $$UI; \
	if [ "$$OK $$DENIED $$REBOUND" != "1 401 403" ]; then echo "ui: got $$OK $$DENIED $$REBOUND, expected 1 401 403"; exit 1; fi; \
	echo "CLI smoke tests passed!"

# Boots VMs, so it needs guest/ (or an installed release) and cannot run on GitHub's runners.
test-pull: build
	python3 Tests/test_pull.py $(BIN)

test-boot: build
	python3 Tests/test_boot.py $(BIN)

dist:
	./scripts/package-release.sh

clean:
	swift package clean
	rm -rf .build dist
