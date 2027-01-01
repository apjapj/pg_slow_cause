EXTENSION = pg_slow_cause
DATA      = pg_slow_cause--0.1.0.sql pg_slow_cause--0.1.0--0.2.0.sql pg_slow_cause--0.2.0.sql \
            pg_slow_cause--0.2.0--0.3.0.sql pg_slow_cause--0.3.0.sql
PGFILEDESC = "pg_slow_cause - what in this plan is making the query slow"

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# The pgTAP suite creates a test-only sibling extension, pg_bloat_cause, from test/fixtures. In CI
# the install step runs before ci/repo-hooks.sh, and the shared runner runs that hook as postgres,
# which cannot write the root-owned extension directory. Let make install place the fixtures there;
# host-mode ci/job.sh does not run make install, so ci/repo-hooks.sh keeps its copy. Gated on CI so
# a developer's make install never shadows a real pg_bloat_cause.
FIXTURES = test/fixtures/pg_bloat_cause.control \
           test/fixtures/pg_bloat_cause--0.6.0.sql \
           test/fixtures/pg_bloat_cause--0.7.0.sql \
           test/fixtures/pg_bloat_cause--0.7.0rc1.sql \
           test/fixtures/pg_bloat_cause--0.7.1.sql

ifneq ($(CI),)
install: install-fixtures

install-fixtures:
	$(INSTALL_DATA) $(addprefix $(srcdir)/, $(FIXTURES)) '$(DESTDIR)$(datadir)/extension/'

.PHONY: install-fixtures
endif

TESTDB ?= postgres
PG ?= 18

prove:
	pg_prove --dbname $(TESTDB) test/*.sql

lint:
	./scripts/lint.sh

check-contract:
	./scripts/check-contract.sh

scenarios:
	./scenarios/run.sh

bench-overhead:
	./scripts/bench-overhead.sh $(if $(REPEAT),--repeat=$(REPEAT),)

check-upgrade:
	./scripts/check-upgrade.sh

check-uninstall:
	./scripts/check-uninstall.sh

check-floor:
	./scripts/check-floor.sh

.PHONY: prove lint check-contract scenarios bench-overhead check-upgrade check-uninstall check-floor
