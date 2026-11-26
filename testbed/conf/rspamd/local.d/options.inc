# Testbed: Rspamd sends every DNS query to the configured recursive resolver.
# tb.sh replaces @NAMESERVER@ (B: 10.10.1.3:53, C: 127.0.0.1:53).
dns {
  nameserver = ["@NAMESERVER@"];
  timeout = 1s;
  retransmits = 2;
  sockets = 16;
}
