# Testbed: no per-message log lines. At "info" Rspamd writes about 1 KB per message to
# /var/log/rspamd/rspamd.log; the file cache this creates is charged to the inspection host's
# memory limit and stalled Rspamd for seconds once the limit was reached (first full run,
# 2026-11-25). Results per message are recorded by the load generator instead.
level = "error";
