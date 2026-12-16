// Mac Catalyst has no Poki launcher library (Poki's Rust build is for iPhone and iPad only; scripts/poki-launcher.sh):
// the Mac is a 发布机 through its own worker, not by driving itself. These stand in for the C ABI so the Mac build links;
// each one says "not available" (NULL or -1), which the Swift side already treats as a driver that cannot start.
#include <TargetConditionals.h>
#if TARGET_OS_MACCATALYST
#include "poki_launcher.h"

PokiLauncher *poki_launcher_new(const char *config_json, poki_event_cb cb, void *context) { return 0; }
int32_t poki_launcher_start(PokiLauncher *launcher) { return -1; }
void poki_launcher_restart(PokiLauncher *launcher) {}
void poki_launcher_stop(PokiLauncher *launcher) {}
char *poki_launcher_status(PokiLauncher *launcher) { return 0; }
void poki_launcher_free(PokiLauncher *launcher) {}
void poki_string_free(char *text) {}
PokiPairing *poki_pair_start(const char *config_json, poki_event_cb cb, void *context) { return 0; }
void poki_pair_cancel(PokiPairing *pairing) {}
void poki_set_remote_pairing_port(uint16_t port) {}
PokiNativeClient *poki_native_client_new(const char *config_json) { return 0; }
int32_t poki_native_client_call(PokiNativeClient *client, const char *request_json, poki_event_cb cb, void *context) { return -1; }
void poki_native_client_free(PokiNativeClient *client) {}
int32_t poki_signer_set_vault(poki_vault_get_cb get, poki_vault_set_cb set, poki_vault_delete_cb del, void *context) { return -1; }
int32_t poki_signer_call(const char *request_json, poki_event_cb cb, void *context) { return -1; }
#endif
