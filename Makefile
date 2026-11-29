CRYSTAL ?= crystal
THREADS ?=
PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
CONFDIR ?= /etc/oxlify
DATADIR ?= /var/lib/oxlify
LOGDIR ?= /var/log/oxlify
CC ?= cc

.PHONY: all build release test fmt clean install uninstall sftp

all: build

build:
	@mkdir -p bin
	$(CRYSTAL) build src/oxlify.cr -o bin/oxlify

release:
	@mkdir -p bin
	$(CRYSTAL) build src/oxlify.cr -o bin/oxlify --release $(if $(THREADS),--threads=$(THREADS))

test:
	$(CRYSTAL) spec

fmt:
	$(CRYSTAL) tool format src spec

sftp:
	@mkdir -p bin
	$(CC) -O2 -Wall -o bin/oxlify-sftp src/sftp/helper.c -lssh

clean:
	rm -rf bin .shards

install: release
	install -d $(DESTDIR)$(BINDIR)
	install -d $(DESTDIR)$(CONFDIR)
	install -d $(DESTDIR)$(DATADIR)/volumes
	install -d $(DESTDIR)$(DATADIR)/backups
	install -d $(DESTDIR)$(DATADIR)/archives
	install -d $(DESTDIR)$(DATADIR)/tmp
	install -d $(DESTDIR)$(LOGDIR)
	install -m 0755 bin/oxlify $(DESTDIR)$(BINDIR)/oxlify
	test -f bin/oxlify-sftp && install -m 0755 bin/oxlify-sftp $(DESTDIR)$(BINDIR)/oxlify-sftp || true
	if [ ! -f $(DESTDIR)$(CONFDIR)/config.json ] && [ -f config/config.example.json ]; then install -m 0640 config/config.example.json $(DESTDIR)$(CONFDIR)/config.json; fi
	install -d $(DESTDIR)/etc/systemd/system
	install -m 0644 deploy/oxlify.service $(DESTDIR)/etc/systemd/system/oxlify.service

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/oxlify
	rm -f $(DESTDIR)$(BINDIR)/oxlify-sftp
