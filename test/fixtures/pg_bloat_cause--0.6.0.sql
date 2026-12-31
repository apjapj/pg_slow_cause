-- Test-only fixture: a release older than the 0.7.0 minimum.
-- It deliberately has no bloat_cause_findings(): the version gate must answer before any call.
CREATE TABLE @extschema@.bloat_cause_older_release (note text);
INSERT INTO @extschema@.bloat_cause_older_release VALUES ('0.6.0 test-only fixture');
