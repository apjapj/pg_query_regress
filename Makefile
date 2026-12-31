EXTENSION = pg_query_regress
DATA      = pg_query_regress--0.1.0.sql pg_query_regress--0.1.0--0.2.0.sql pg_query_regress--0.2.0.sql pg_query_regress--0.2.0--0.3.0.sql pg_query_regress--0.3.0.sql
PGFILEDESC = "pg_query_regress - what got slower since yesterday"

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

TESTDB ?= postgres
PG ?= 18

prove:
	pg_prove --dbname $(TESTDB) test/*.sql

defects:
	./scripts/check-defects.sh --local

scenarios:
	./scenarios/run.sh

lint:
	./scripts/lint.sh

check-contract:
	./scripts/check-contract.sh

# The read-side overhead benchmark: one query_regress() and query_regress_text() call beside a
# hand-written history count, median of N calls over a stated rolled-back fixture.
bench-overhead:
	./scripts/bench-overhead.sh --force $(if $(STATEMENTS),--statements=$(STATEMENTS),) $(if $(N),--repeat=$(N),)

# The release state: no older installable version, and a clean drop after the history and alert
# tables exist.
check-upgrade:
	./scripts/check-upgrade.sh

check-uninstall:
	./scripts/check-uninstall.sh

# The PostgreSQL 13 refusal and the 35-day prune default are the two release behaviours that the
# six-major matrix cannot exercise directly. The floor script proves the guard; test/11 proves the
# prune default.
check-floor:
	./scripts/check-floor.sh

.PHONY: prove defects scenarios lint check-contract bench-overhead check-upgrade check-uninstall \
        check-floor
