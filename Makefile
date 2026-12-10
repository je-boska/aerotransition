PREFIX  = $(HOME)/.local/bin
LABEL   = local.aerotransition
PLIST   = $(HOME)/Library/LaunchAgents/$(LABEL).plist
DOMAIN  = gui/$(shell id -u)
CERT    = local-codesign

# Sign with the self-signed cert from `make cert` if present, so macOS keeps the
# Screen Recording permission across rebuilds. Falls back to ad-hoc signing.
SIGN_ID = $(shell security find-certificate -c $(CERT) >/dev/null 2>&1 && echo $(CERT) || echo -)

.PHONY: all install uninstall restart logs cert clean

all: aerotransition

aerotransition: aerotransition.swift
	xcrun swiftc -O $< -o $@
	codesign --force --sign "$(SIGN_ID)" --identifier $(LABEL) $@

install: aerotransition
	mkdir -p $(PREFIX)
	rm -f $(PREFIX)/aerotransition
	cp aerotransition $(PREFIX)/aerotransition
	sed -e "s|@BIN@|$(PREFIX)/aerotransition|g" -e "s|@HOME@|$(HOME)|g" $(LABEL).plist.in > $(PLIST)
	-launchctl bootout $(DOMAIN)/$(LABEL) 2>/dev/null
	sleep 1
	launchctl bootstrap $(DOMAIN) $(PLIST)

uninstall:
	-launchctl bootout $(DOMAIN)/$(LABEL)
	rm -f $(PLIST) $(PREFIX)/aerotransition

restart:
	launchctl kickstart -k $(DOMAIN)/$(LABEL)

logs:
	tail -f $(HOME)/Library/Logs/aerotransition.log

# One-time: self-signed code-signing certificate in the login keychain.
cert:
	@if security find-certificate -c $(CERT) >/dev/null 2>&1; then echo "$(CERT) already exists"; exit 0; fi; \
	d=$$(mktemp -d) && trap 'rm -rf "$$d"' EXIT && \
	printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=$(CERT)\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' > $$d/cnf && \
	/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config $$d/cnf -keyout $$d/key.pem -out $$d/cert.pem 2>/dev/null && \
	pw=$$(/usr/bin/openssl rand -hex 16) && \
	/usr/bin/openssl pkcs12 -export -inkey $$d/key.pem -in $$d/cert.pem -name $(CERT) -out $$d/cs.p12 -passout pass:$$pw && \
	security import $$d/cs.p12 -k $(HOME)/Library/Keychains/login.keychain-db -P $$pw -T /usr/bin/codesign && \
	echo "created $(CERT)"

clean:
	rm -f aerotransition
