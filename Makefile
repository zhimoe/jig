.PHONY: build release test e2e fmt check cross bench clean

build:
	zig build

release:
	zig build -Doptimize=ReleaseFast

test:
	zig build test

e2e: release
	python3 tests/e2e.py

fmt:
	zig fmt src/

check:
	zig fmt --check src/
	python3 scripts/check_deprecated.py src

cross:
	./scripts/cross.sh

bench:
	./scripts/bench.sh

clean:
	rm -rf zig-out .zig-cache
