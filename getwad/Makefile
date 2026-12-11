# Build the Unix GetWAD 2.9 front end.
#
# Upstream sources are Hippocrates Sendoukas's GetWAD 2.9 (2023-09-14),
# https://getwad.zdaemon.org/getwad29-src.7z
# This Makefile is not part of that release. It compiles the command-line
# program against the system libcurl and zlib, using the curl headers shipped
# in src/curl/ so a curl -dev package is not required.
#
# Altered from the upstream unix makefile: include path, 64-bit mode, and a
# link line that works when the system has libcurl.so.N but no libcurl.so
# symlink (typical without libcurl-dev).

CC      ?= cc
# GETWAD_INI_PATH: upstream always reads and writes /usr/local/etc/getwad.ini.
# A normal user cannot create that file, so the freshly downloaded search list
# was discarded and the built-in stale pages were used instead. The default
# keeps the list in the invoking user's home directory.
GETWAD_INI_PATH ?= $(HOME)/.getwad.ini
CFLAGS  ?= -O2 -Wall -D__64_BIT__=1 \
	-DGETWAD_INI_PATH=\"$(GETWAD_INI_PATH)\" \
	-Wno-switch -Wno-unused-result -Wno-format-overflow \
	-Wno-unused-but-set-variable -Wno-incompatible-pointer-types \
	-Wno-discarded-qualifiers -Wno-unused-function \
	-Wno-maybe-uninitialized -Wno-deprecated-declarations
CPPFLAGS += -Isrc
LDFLAGS ?=

CURL_LIB := $(firstword $(wildcard /usr/lib/*/libcurl.so /usr/lib/libcurl.so \
	/usr/lib/*/libcurl.so.* /usr/lib/libcurl.so.*))
ifeq ($(CURL_LIB),)
  $(error libcurl was not found. Install the curl shared library.)
endif

SRCS = src/getwade.c src/getwad.c src/inet.c src/base64.c src/unzip.c src/misc.c

.PHONY: all clean
all: getwad

getwad: $(SRCS)
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ $(SRCS) $(LDFLAGS) -lz -lpthread $(CURL_LIB)

clean:
	rm -f getwad
