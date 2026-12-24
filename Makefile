# SPDX-License-Identifier: Apache-2.0
.PHONY: build test bench reference clean

build:
	mkdir -p build
	./tools/ore.sh --exe tests/cases/fib.ore build/fib

test:
	./test.sh

bench:
	./bench/bench.sh

reference:
	cargo build --release

clean:
	rm -f build/fib
	if [ -d target ]; then cargo clean; fi
