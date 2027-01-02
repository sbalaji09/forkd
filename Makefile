all: forkd forkd-core

forkd: forkd.c run.c run.h proto.h
	clang -O2 -Wall $(CC_EXTRA) forkd.c run.c -o forkd

forkd-core: forkd.m run.c run.h proto.h forkd.entitlements
	clang -fobjc-arc -Wall $(CC_EXTRA) -framework Foundation -framework Virtualization -framework Network -framework Security forkd.m run.c -o forkd-core
	codesign -s - --entitlements forkd.entitlements -f forkd-core

guest:
	./build-guest.sh

test: proto_test.c proto.h
	clang -Wall $(CC_EXTRA) proto_test.c -o proto_test && ./proto_test

.PHONY: all guest test

escape-test: forkd forkd-core
	tests/escape/run.sh
	tests/escape/run.sh --cache
	tests/escape/secrets.sh
	tests/escape/deps.sh

create-test: forkd forkd-core
	tests/create/run.sh

deps-test: forkd forkd-core
	tests/deps/native.sh
	tests/deps/timeout.sh

race-test: forkd forkd-core
	tests/race/run.sh
	tests/race/spawn.sh

merge-test:
	tests/merge/run.sh

tree-test: forkd forkd-core
	tests/tree/run.sh

check-test: forkd forkd-core
	tests/check/run.sh

keep-test: forkd forkd-core
	tests/keep/run.sh

mcp-test: forkd forkd-core
	tests/mcp/compare.py

handoff-test: forkd forkd-core
	tests/handoff/run.sh

persist-test: forkd forkd-core
	tests/persist/run.sh

idle-test: forkd forkd-core
	tests/idle/run.sh

disk-test: forkd forkd-core
	tests/disk/run.sh

grade-test: forkd forkd-core
	tests/grade/run.sh

py-test: forkd forkd-core
	tests/py/run.sh

trace-test: forkd forkd-core
	tests/trace/run.sh

.PHONY: trace-test disk-test grade-test py-test escape-test mcp-test keep-test create-test deps-test race-test merge-test tree-test check-test handoff-test persist-test idle-test

bench: forkd forkd-core
	bench/run.py

bench-latency: forkd forkd-core
	bench/run.py --latency

bench-memory: forkd forkd-core
	bench/run.py --memory --pressure

.PHONY: bench bench-latency bench-memory

image-test: forkd forkd-core
	tests/image/run.sh

.PHONY: image-test
