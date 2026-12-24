SPINEL ?= spinel
LZ4_PREFIX ?= $(shell brew --prefix lz4)
OPT ?= -O 2
ASSETS := $(wildcard libexec/*.applescript) libexec/pi-session-tracker.ts
PREFIX ?= /usr/local

.PHONY: all test install
all: target/rz

target/rz: bin/rz.rb $(wildcard lib/*.rb lib/rz/*.rb) $(ASSETS) target/platform.o Makefile
	"$(SPINEL)" --strict-require $(OPT) $(foreach file,$(ASSETS),--embed-file="$(abspath $(file))") \
		--link target/platform.o --link "$(LZ4_PREFIX)/lib/liblz4.a" $< -o $@

target/platform.o: native/platform.c
	mkdir -p target
	$(CC) -O2 -Wall -Wextra -I"$(LZ4_PREFIX)/include" -c $< -o $@

test: target/rz
	ruby test/rz_test.rb
	node --test test/pi-session-tracker.test.mjs

install: target/rz
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 target/rz "$(DESTDIR)$(PREFIX)/bin/rz"
