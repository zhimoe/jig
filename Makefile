.PHONY: build release dist test test-core lib e2e e2e-sdk ts-sdk c-abi-smoke fmt check arch arch-ratchet mutation cross fuzz tsan bench compare clean

E2E_BIN ?= zig-out/safe/bin/jig
FUZZ_ITERS ?= 10000
CC ?= cc

build:
	zig build

release:
	zig build -Doptimize=ReleaseFast

# Build a ReleaseFast binary for a Zig target triple under zig-out/<target>/.
# Example: make dist TARGET=x86_64-windows
dist:
	@test -n "$(TARGET)" || (echo "usage: make dist TARGET=<zig-target>" >&2; exit 2)
	zig build -Doptimize=ReleaseFast -Dtarget=$(TARGET) --prefix zig-out/$(TARGET)

test:
	zig build test

test-core:
	zig build test-core

lib:
	zig build lib

# e2e runs a Safety build so allocator leak reports are emitted and asserted
# by tests/e2e.py. It installs into zig-out/safe/ to leave zig-out/bin/jig
# (ReleaseFast, used for benchmarks) untouched. All build outputs stay under
# zig-out/: safe E2E builds in zig-out/safe/, cross-target binaries in
# zig-out/<target>/ (make dist TARGET=...).
e2e:
	zig build -Doptimize=ReleaseSafe --prefix zig-out/safe
	zig build lib -Doptimize=ReleaseSafe --prefix zig-out/safe
	python3 tests/e2e.py $(E2E_BIN)

e2e-sdk: e2e
	JIG_BIN=$(CURDIR)/$(E2E_BIN) python3 -m unittest discover -s sdk/python/tests -v

ts-sdk:
	zig build -Doptimize=ReleaseFast
	cd sdk/typescript && JIG_BIN=$(CURDIR)/zig-out/bin/jig node --test test/*.test.ts

c-abi-smoke:
	$(CC) -std=c11 -I zig-out/safe/include tests/c_abi_smoke.c -L zig-out/safe/lib -ljig -Wl,-rpath,$(CURDIR)/zig-out/safe/lib -o /tmp/jig-c-abi-smoke
	/tmp/jig-c-abi-smoke

fmt:
	zig fmt src/

check:
	zig fmt --check src/ build.zig
	python3 scripts/check_deprecated.py src
	python3 scripts/check_arch.py
	python3 scripts/check_arch_ratchet.py

arch:
	python3 scripts/check_arch.py

arch-ratchet:
	python3 scripts/check_arch_ratchet.py

mutation:
	python3 scripts/mutation_gate.py

cross:
	./scripts/cross.sh

fuzz:
	zig build fuzz -Doptimize=ReleaseSafe --fuzz=$(FUZZ_ITERS)

tsan:
	zig build test -Doptimize=ReleaseSafe -Dsanitize-thread=true --summary all

bench:
	./scripts/bench.sh

compare:
	python3 scripts/compare.py zig-out/bin/jig --runs 20
	python3 scripts/compare_tasks.py zig-out/bin/jig --runs 5

clean:
	rm -rf zig-out .zig-cache
