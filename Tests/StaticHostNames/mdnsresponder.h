#include <dns_sd.h>
#include <stdbool.h>

/// A stand-in for mDNSResponder. The linker takes these dns_sd calls before the system's.
void stand_in_set(DNSServiceErrorType connect, DNSServiceErrorType reply, double delay);
/// Connections made so far, and records held by the open ones that were confirmed.
int stand_in_connections(void);
int stand_in_records(void);
/// Ends every open connection as a crash of mDNSResponder does.
void stand_in_crash(void);
