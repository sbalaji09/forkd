forkd: forkd.m proto.h forkd.entitlements
	clang -fobjc-arc -Wall -framework Foundation -framework Virtualization forkd.m -o forkd
	codesign -s - --entitlements forkd.entitlements -f forkd

guest:
	./build-guest.sh

test: proto_test.c proto.h
	clang -Wall proto_test.c -o proto_test && ./proto_test

.PHONY: guest test

escape-test: forkd
	tests/escape/run.sh

.PHONY: escape-test

bench: forkd
	bench/run.py

bench-latency: forkd
	bench/run.py --latency

.PHONY: bench bench-latency
