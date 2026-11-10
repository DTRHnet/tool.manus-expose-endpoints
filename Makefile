SHELL := /bin/bash
BUNDLE := manus-expose-endpoints.zip

.PHONY: verify lint test units integration bundle clean help

help:
	@printf 'make targets:\n'
	@printf '  lint        shellcheck + bash syntax check\n'
	@printf '  test        offline test suite (~1 minute)\n'
	@printf '  units       systemd-analyze verify on the generated units\n'
	@printf '  integration live bore.pub round trip (needs network)\n'
	@printf '  verify      lint + test + units\n'
	@printf '  bundle      rebuild $(BUNDLE)\n'
	@printf '  clean       remove scratch directories\n'

lint:
	shellcheck -S warning -x \
		scripts/setup-public-ssh.sh \
		scripts/public-ssh-watchdog.sh \
		scripts/mee-supervise.sh \
		scripts/lib/common.sh
	@for f in scripts/*.sh scripts/lib/common.sh tests/*.sh tests/stubs/*; do \
		bash -n "$$f" || exit 1; \
	done
	@printf 'lint: clean\n'

test:
	tests/run-tests.sh

units:
	tests/verify-units.sh

integration:
	RUN_NETWORK_TESTS=1 tests/integration-relay.sh

verify: lint test units

bundle:
	rm -f $(BUNDLE)
	zip -q -r $(BUNDLE) SKILL.md README.md CHANGELOG.md main.png scripts \
		-x 'scripts/.work/*' -x '*/.git/*'
	@unzip -l $(BUNDLE) | tail -n +2

clean:
	rm -rf .work tests/.work
