# SPDX-License-Identifier: Apache-2.0
ORE=target/release/ore

build:
	cargo build --release

test: build
	./test.sh

bench: build
	./bench/bench.sh

clean:
	cargo clean

.PHONY: build test bench clean
