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
#
# `make static` is what the release job runs. It links musl, curl, libressl
# and zlib into one file, so the published binary does not need the host's
# libcurl or a particular glibc. A checkout uses `make`, which links the
# shared libraries on that machine.

CC      ?= cc
# The search list is getwad.ini next to the binary. Upstream always used
# /usr/local/etc/getwad.ini, which a normal user cannot write, so a fetched
# master list was discarded. A path baked from $(HOME) is just as wrong: a
# release built on CI would keep the runner's home. The program finds the
# file from its own path (see getwad_ini_beside_binary).
CFLAGS  ?= -O2 -Wall -D__64_BIT__=1 \
	-Wno-switch -Wno-unused-result -Wno-format-overflow \
	-Wno-unused-but-set-variable -Wno-incompatible-pointer-types \
	-Wno-discarded-qualifiers -Wno-unused-function \
	-Wno-maybe-uninitialized -Wno-deprecated-declarations \
	-Wno-restrict
SOURCE_DIR := $(dir $(abspath $(firstword $(MAKEFILE_LIST))))src
CPPFLAGS += -I$(SOURCE_DIR)
LDFLAGS ?=

# Debian keeps the shared library under /usr/lib/<triplet>/. Oracle Linux,
# RHEL and Fedora keep it in /usr/lib64 and often ship libcurl.so.4 with no
# unversioned libcurl.so unless the -devel package is installed.
CURL_LIB := $(firstword $(wildcard \
	/usr/lib/*/libcurl.so /usr/lib/libcurl.so /usr/lib64/libcurl.so \
	/usr/lib/*/libcurl.so.* /usr/lib/libcurl.so.* /usr/lib64/libcurl.so.*))
ifeq ($(CURL_LIB),)
  $(error libcurl was not found. Install the curl shared library.)
endif

# Versions of the libraries baked into the release binary. The release job
# builds each of these with musl and then links getwad against the .a files.
ZLIB_VERSION    ?= 1.3.1
LIBRESSL_VERSION ?= 4.0.0
CURL_VERSION    ?= 8.11.1
MUSL_PREFIX     ?= /tmp/getwad-musl
# musl-gcc is a wrapper. The real compiler is what it names after -specs.
MUSL_CC         := musl-gcc

SRCS := $(addprefix $(SOURCE_DIR)/,getwade.c getwad.c inet.c base64.c unzip.c misc.c)
HEADERS := $(wildcard $(SOURCE_DIR)/*.h $(SOURCE_DIR)/curl/*.h)

.PHONY: all clean static
all: getwad

getwad: $(SRCS) $(HEADERS)
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ $(SRCS) $(LDFLAGS) -lz -lpthread $(CURL_LIB)

# One file. No NEEDED entries, so it starts on a machine whose glibc is older
# than the one that built it, and on a machine that has no libcurl.
static: $(MUSL_PREFIX)/lib/libcurl.a
	$(MUSL_CC) $(CFLAGS) $(CPPFLAGS) -I$(MUSL_PREFIX)/include -static \
		-o getwad $(SRCS) \
		$(MUSL_PREFIX)/lib/libcurl.a \
		$(MUSL_PREFIX)/lib/libssl.a \
		$(MUSL_PREFIX)/lib/libcrypto.a \
		$(MUSL_PREFIX)/lib/libz.a \
		-lpthread

$(MUSL_PREFIX)/lib/libz.a:
	mkdir -p $(MUSL_PREFIX)/src
	curl -fsSL -o $(MUSL_PREFIX)/src/zlib.tar.gz \
		https://github.com/madler/zlib/releases/download/v$(ZLIB_VERSION)/zlib-$(ZLIB_VERSION).tar.gz
	tar -xzf $(MUSL_PREFIX)/src/zlib.tar.gz -C $(MUSL_PREFIX)/src
	cd $(MUSL_PREFIX)/src/zlib-$(ZLIB_VERSION) && \
		CC=$(MUSL_CC) ./configure --static --prefix=$(MUSL_PREFIX) && \
		$(MAKE) && $(MAKE) install

$(MUSL_PREFIX)/lib/libssl.a: $(MUSL_PREFIX)/lib/libz.a
	curl -fsSL -o $(MUSL_PREFIX)/src/libressl.tar.gz \
		https://ftp.openbsd.org/pub/OpenBSD/LibreSSL/libressl-$(LIBRESSL_VERSION).tar.gz
	tar -xzf $(MUSL_PREFIX)/src/libressl.tar.gz -C $(MUSL_PREFIX)/src
	cd $(MUSL_PREFIX)/src/libressl-$(LIBRESSL_VERSION) && \
		CC=$(MUSL_CC) ./configure --prefix=$(MUSL_PREFIX) \
			--disable-shared --enable-static && \
		$(MAKE) && $(MAKE) install

$(MUSL_PREFIX)/lib/libcurl.a: $(MUSL_PREFIX)/lib/libssl.a $(MUSL_PREFIX)/lib/libz.a
	curl -fsSL -o $(MUSL_PREFIX)/src/curl.tar.gz \
		https://github.com/curl/curl/releases/download/curl-$(subst .,_,$(CURL_VERSION))/curl-$(CURL_VERSION).tar.gz
	tar -xzf $(MUSL_PREFIX)/src/curl.tar.gz -C $(MUSL_PREFIX)/src
	cd $(MUSL_PREFIX)/src/curl-$(CURL_VERSION) && \
		CC=$(MUSL_CC) PKG_CONFIG_PATH=$(MUSL_PREFIX)/lib/pkgconfig \
		PKG_CONFIG_LIBDIR=$(MUSL_PREFIX)/lib/pkgconfig \
		./configure --prefix=$(MUSL_PREFIX) \
			--disable-shared --enable-static \
			--with-openssl=$(MUSL_PREFIX) --with-zlib=$(MUSL_PREFIX) \
			--disable-ldap --disable-ldaps \
			--without-libssh2 --without-libpsl --without-brotli \
			--without-zstd --without-nghttp2 --without-libidn2 \
			--without-librtmp --disable-manual && \
		$(MAKE) && $(MAKE) install

clean:
	rm -f getwad
